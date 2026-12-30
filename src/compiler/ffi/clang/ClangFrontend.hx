package compiler.ffi.clang;

import compiler.core.DiskFiles;
import compiler.core.DynamicJson;
import std.process.Environment;
import std.process.OperatingSystem;
import std.time.Clock;
import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.ProcessOutputCapture;
import compiler.ffi.ProcessOutputCapture.ProcessCaptureResult;
import compiler.ffi.clang.ClangInvocation.ClangInvocationOptions;
import compiler.ffi.clang.ClangRecordLayouts.RecordLayout;
import compiler.ffi.clang.ClangVtableLayouts.VtableLayout;
import compiler.core.Paths;
import runtime.SystemRandom;
import std.text.Format;
import std.regex.Regex;

typedef ClangFrontendResult = {
	final ast:Dynamic;
	final layouts:Map<String, RecordLayout>;
	final vtableLayouts:Map<String, VtableLayout>;
}

private typedef VtableProbeMethod = {
	final name:String;
	final argumentCount:Int;
}

/** Runs Clang once for AST semantics and once for target record layouts. */
class ClangFrontend {
	public static function run(options:ClangInvocationOptions):ClangFrontendResult {
		var invocation = new ClangInvocation(options),
			base = invocation.arguments(),
			astProcess = ProcessOutputCapture.capture(options.clang, base.concat([
				"-Xclang",
				"-ast-dump=json",
				"-fsyntax-only",
				options.header
			]),
				ProcessOutputCapture.defaultDiagnosticLimit);
		if (astProcess.exitCode != 0)
			throw new InternalError('Clang could not import ${options.header}:\n${diagnostics(astProcess.stderr, astProcess.stderrTruncated)}');
		var ast = DynamicJson.parse(astProcess.stdout),
			layoutInput = options.language == "c++" ? cxxLayoutProbe(options.header, ast,
				options.includes) : options.header,
			layoutProcess:ProcessCaptureResult;
		try {
			layoutProcess = ProcessOutputCapture.capture(options.clang, base.concat([
				"-Xclang",
				options.language == "c++" ? "-fdump-record-layouts" : "-fdump-record-layouts-complete",
				"-fsyntax-only",
				layoutInput
			]), null);
		} catch (error:Exception) {
			if (options.language == "c++" && layoutInput != options.header)
				DiskFiles.deleteFile(layoutInput);
			throw error;
		}
		if (options.language == "c++" && layoutInput != options.header)
			DiskFiles.deleteFile(layoutInput);
		if (layoutProcess.exitCode != 0)
			throw new InternalError('Clang could not calculate layouts for ${options.header}:\n${diagnostics(layoutProcess.stderr, layoutProcess.stderrTruncated)}');
		var vtableText = options.language == "c++" && itaniumTarget(options.target) ? cxxVtableDump(options, ast) : "";
		return {
			ast: ast,
			layouts: ClangRecordLayouts.parse(layoutProcess.stdout + layoutProcess.stderr),
			vtableLayouts: ClangVtableLayouts.parse(vtableText)
		};
	}

	static function cxxVtableDump(options:ClangInvocationOptions, ast:Dynamic):String {
		var probePath = cxxVtableProbe(options.header, ast, options.includes),
			invocation = new ClangInvocation(options),
			process:ProcessCaptureResult;
		try {
			process = ProcessOutputCapture.capture(options.clang,
				invocation.arguments().concat([
					"-Xclang",
					"-fdump-vtable-layouts",
					"-c",
					probePath,
					"-o",
					platformNullDevice()
				]), null);
		} catch (error:Exception) {
			if (DiskFiles.exists(probePath))
				DiskFiles.deleteFile(probePath);
			throw error;
		}
		if (DiskFiles.exists(probePath))
			DiskFiles.deleteFile(probePath);
		if (process.exitCode != 0)
			return "";
		return process.stdout + process.stderr;
	}

	static function platformNullDevice():String
		return Environment.operatingSystem() == OperatingSystem.Windows ? "NUL" : "/dev/null";

	static function itaniumTarget(target:String):Bool {
		var value = target.toLowerCase();
		return !value.contains("windows") && !value.contains("msvc") && !value.contains("mingw");
	}

	static function cxxLayoutProbe(header:String, ast:Dynamic, includes:Array<String>):String {
		var sourcePath = DiskFiles.fullPath(header),
			roots = [DiskFiles.fullPath(Paths.directory(sourcePath))],
			names:Array<String> = [],
			seen:Map<String, Bool> = [];
		for (include in includes)
			roots.push(DiskFiles.fullPath(include));
		collectCxxRecords(ast, [], null, sourcePath, roots, names, seen);
		var tempRoot:Null<String> = Environment.variable("TMPDIR");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = Environment.variable("TEMP");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = Environment.variable("TMP");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = "/tmp";
		var suffix = '${Clock.unixTime()}'.replace(".", "_") + "-" + Format.hex(SystemRandom.next(0x7fffffff),
			8).toUpperCase(),
			probePath = Paths.join([tempRoot, 'haxeon-cxx-layout-$suffix.cpp']),
			includePath = sourcePath.replace("\\", "/").replace('"', '\\"'),
			content = new StringBuilder();
		content.append('#include "$includePath"\n');
		for (name in names)
			content.append('static_assert(sizeof($name) > 0, "Haxeon C++ layout probe");\n');
		DiskFiles.writeText(probePath, content.toString());
		return probePath;
	}

	static function cxxVtableProbe(header:String, ast:Dynamic, includes:Array<String>):String {
		var sourcePath = DiskFiles.fullPath(header),
			roots = [DiskFiles.fullPath(Paths.directory(sourcePath))],
			names:Array<String> = [],
			seen:Map<String, Bool> = [],
			methods:Map<String, Array<VtableProbeMethod>> = [];
		for (include in includes)
			roots.push(DiskFiles.fullPath(include));
		collectConstructibleCxxRecords(ast, [], null, sourcePath, roots, names, seen, methods);
		var tempRoot:Null<String> = Environment.variable("TMPDIR");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = Environment.variable("TEMP");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = Environment.variable("TMP");
		if (tempRoot == null || tempRoot.isEmpty())
			tempRoot = "/tmp";
		var suffix = '${Clock.unixTime()}'.replace(".", "_") + "-" + Format.hex(SystemRandom.next(0x7fffffff),
			8).toUpperCase(),
			probePath = Paths.join([tempRoot, 'haxeon-cxx-vtable-$suffix.cpp']),
			includePath = sourcePath.replace("\\", "/").replace('"', '\\"'),
			content = new StringBuilder();
		content.append('#include "$includePath"\n');
		for (index in 0...names.length) {
			var name = names[index], probeMethods = methods.get(name);
			if (probeMethods == null || probeMethods.length == 0)
				continue;
			content.append('static $name haxeon_vtable_value_$index;\n');
			content.append('int haxeon_vtable_use_$index() {\n');
			for (method in probeMethods)
				content.append('    (void)haxeon_vtable_value_$index.${method.name}(${[for (_ in 0...method.argumentCount) "{}"].join(", ")});\n');
			content.append('}\n');
		}
		DiskFiles.writeText(probePath, content.toString());
		return probePath;
	}

	static function collectConstructibleCxxRecords(node:Dynamic, namespaces:Array<String>, owner:Null<String>,
			currentFile:String, roots:Array<String>,
			names:Array<String>, seen:Map<String, Bool>, methods:Map<String, Array<VtableProbeMethod>>):Void {
		if (node == null)
			return;
		currentFile = ClangAstTools.updateFile(node, currentFile);
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			qualifiedOwner = owner;
		if (kind == "NamespaceDecl") {
			var nested = namespaces.copy();
			if (name != null && !name.isEmpty())
				nested.push(name);
			for (child in ClangAstTools.children(node))
				collectConstructibleCxxRecords(child, nested, owner, currentFile, roots, names, seen, methods);
			return;
		}
		if (kind == "CXXRecordDecl") {
			var location:Dynamic = ClangAstTools.field(node, "loc"),
				includedFrom:Dynamic = ClangAstTools.field(location, "includedFrom"),
				user = includedFrom == null && ClangAstTools.isUserDeclaration(node, roots, currentFile),
				definitionData:Dynamic = ClangAstTools.field(node, "definitionData");
			if (name != null
				&& !name.isEmpty()
				&& !ClangAstTools.boolField(node, "isImplicit")
				&& ClangAstTools.boolField(node, "completeDefinition")
				&& user
				&& !ClangAstTools.boolField(definitionData, "isAbstract")) {
				var qualified = qualify(name, namespaces, owner);
				if (validQualifiedName(qualified) && !seen.exists(qualified)) {
					seen.set(qualified, true);
					names.push(qualified);
					var probeMethods:Array<VtableProbeMethod> = [],
						access = "private";
					for (child in ClangAstTools.children(node)) {
						var childKind:Null<String> = ClangAstTools.stringField(child, "kind");
						if (childKind == "AccessSpecDecl") {
							access = ClangAstTools.stringField(child, "access") ?? access;
							continue;
						}
						if (access == "public" && childKind == "CXXMethodDecl"
							&& ClangAstTools.boolField(child, "virtual")) {
							var methodName:Null<String> = ClangAstTools.stringField(child, "name"),
								argumentCount = 0;
							for (parameter in ClangAstTools.children(child))
								if (ClangAstTools.stringField(parameter, "kind") == "ParmVarDecl")
									argumentCount++;
							if (methodName != null && !methodName.startsWith("operator"))
								probeMethods.push({name: (methodName: String), argumentCount: argumentCount});
						}
					}
					methods.set(qualified, probeMethods);
				}
				qualifiedOwner = qualified;
			}
			for (child in ClangAstTools.children(node))
				if (ClangAstTools.stringField(child, "kind") == "CXXRecordDecl")
					collectConstructibleCxxRecords(child, namespaces, qualifiedOwner, currentFile, roots, names, seen,
						methods);
			return;
		}
		for (child in ClangAstTools.children(node))
			collectConstructibleCxxRecords(child, namespaces, owner, currentFile, roots, names, seen, methods);
	}

	static function collectCxxRecords(node:Dynamic, namespaces:Array<String>, owner:Null<String>, currentFile:String,
			roots:Array<String>,
			names:Array<String>, seen:Map<String, Bool>):Void {
		if (node == null)
			return;
		currentFile = ClangAstTools.updateFile(node, currentFile);
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			qualifiedOwner = owner;
		if (kind == "NamespaceDecl") {
			var nested = namespaces.copy();
			if (name != null && !name.isEmpty())
				nested.push(name);
			for (child in ClangAstTools.children(node))
				collectCxxRecords(child, nested, owner, currentFile, roots, names, seen);
			return;
		}
		if (kind == "CXXRecordDecl") {
			var location:Dynamic = ClangAstTools.field(node, "loc"),
				includedFrom:Dynamic = ClangAstTools.field(location, "includedFrom"),
				user = includedFrom == null && ClangAstTools.isUserDeclaration(node, roots, currentFile);
			if (name != null
				&& !name.isEmpty()
				&& !ClangAstTools.boolField(node, "isImplicit")
				&& ClangAstTools.boolField(node, "completeDefinition")
				&& user) {
				var qualified = qualify(name, namespaces, owner);
				if (validQualifiedName(qualified) && !seen.exists(qualified)) {
					seen.set(qualified, true);
					names.push(qualified);
				}
				qualifiedOwner = qualified;
			}
			for (child in ClangAstTools.children(node))
				if (ClangAstTools.stringField(child, "kind") == "CXXRecordDecl")
					collectCxxRecords(child, namespaces, qualifiedOwner, currentFile, roots, names, seen);
			return;
		}
		for (child in ClangAstTools.children(node))
			collectCxxRecords(child, namespaces, owner, currentFile, roots, names, seen);
	}

	static function qualify(name:String, namespaces:Array<String>, owner:Null<String>):String {
		if (name.contains("::") || name.startsWith("::"))
			return name.removePrefix("::");
		if (owner != null)
			return owner + "::" + name;
		return namespaces.length == 0 ? name : namespaces.join("::") + "::" + name;
	}

	static function validQualifiedName(name:String):Bool {
		for (part in name.split("::")) {
			if (part.isEmpty() || !Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(part))
				return false;
		}
		return true;
	}

	static function diagnostics(text:String, truncated:Bool):String
		return truncated
			? '$text\n[Clang diagnostics truncated after ${ProcessOutputCapture.defaultDiagnosticLimit} bytes]' : text;
}
