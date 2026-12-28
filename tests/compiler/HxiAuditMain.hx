import compiler.ffi.clang.CDeclarationFilter;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiAudit;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;

class HxiAuditMain {
	static function main():Void {
		var targets = ["x86_64-linux-gnu", "x86_64-w64-windows-gnu"],
			portable = HxiAudit.audit("tests/ffi/audit_portable.h", targets, ["tests/ffi"], "portable-abi64"),
			drift = HxiAudit.audit("tests/ffi/audit_drift.h", targets, ["tests/ffi"], "portable-abi64"),
			portable32Targets = ["wasm32-unknown-wasi", "wasm32-unknown-emscripten"],
			portable32 = HxiAudit.audit("tests/ffi/audit_portable.h", portable32Targets, ["tests/ffi"],
				"portable-abi32");
		if (!portable.identical || portable.issues.length != 0)
			throw "portable ABI fixture should pass";
		var longName = StringTools.rpad("audit", "x", 61);
		if (!HxiAudit.audit("tests/ffi/audit_portable.h", targets, ["tests/ffi"], "portable-abi64", "audit",
			longName).identical)
			throw "target spelling should not affect layout during a portable ABI comparison";
		if (drift.identical || drift.issues.length == 0 || drift.issues[0].kind != "abi-drift")
			throw "target ABI drift should be diagnosed";
		if (!portable32.identical || portable32.issues.length != 0)
			throw "portable 32-bit ABI fixture should pass";
		var wrongWidth = HxiAudit.audit("tests/ffi/audit_portable.h", ["x86_64-linux-gnu", "i686-linux-gnu"],
			["tests/ffi"], "portable-abi64");
		if (wrongWidth.identical || wrongWidth.issues.filter(issue -> issue.kind == "non-portable-target").length != 1)
			throw "portable-abi64 should reject 32-bit targets";
		var canonical = HxiParser.parse("canonical.hxi",
			HxiAudit.canonical("tests/ffi/audit_portable.h", targets[0], ["tests/ffi"]));
		if (canonical.target != "portable-abi64" || HxiAbi.forInterface(canonical).pointerBits != 64)
			throw "canonical audit output should carry the portable 64-bit target contract";
		var canonical32 = HxiParser.parse("canonical32.hxi",
			HxiAudit.canonical("tests/ffi/audit_portable.h", portable32Targets[0], ["tests/ffi"], null, null, null,
			null, null, "portable-abi32"));
		if (canonical32.target != "portable-abi32" || HxiAbi.forInterface(canonical32).pointerBits != 32)
			throw "canonical audit output should carry the portable 32-bit target contract";
		if (Needed.present(canonical.documentation.get("audit_open"),
			"canonical.documentation.get(\"audit_open\")").raw.indexOf("fixture handle") < 0)
			throw "canonical audit output should preserve Doxygen comments";
		checkParts(targets);
		Sys.println("PASS: C header ABI audit compares normalized target models");
	}

	/** One header may be two interfaces: a filter picks each part's declarations, and leaves a dependency's to it. */
	static function checkParts(targets:Array<String>):Void {
		var header = "tests/ffi/audit_portable.h",
			base = part(header, new CDeclarationFilter(["audit_*"], ["audit_opt*"])),
			names = [for (declaration in base.declarations) HxiAudit.declarationName(declaration)];
		if (names.join(",") != "audit_options")
			throw 'an excluded name should be left out unless it is kept, got $names';
		if (part(header, new CDeclarationFilter([], ["audit_handle"]), [header]).declarations.length != 1)
			throw "a kept name should be taken from an excluded header";
		var owned = [for (declaration in base.declarations) HxiAudit.declarationName(declaration) => declaration],
			filter = new CDeclarationFilter([], ["*"], owned),
			rest = part(header, filter, null, ["base"]);
		if (rest.declarations.length != 2
			|| Lambda.exists(rest.declarations, value -> HxiAudit.declarationName(value) == "audit_options"))
			throw "what a dependency declares should be left to it";
		if (!HxiAudit.audit(header, targets, ["tests/ffi"], "portable-abi64", "audit", "rest", ["base"], null, [base],
			null, filter).identical)
			throw "a part should be audited with the types of its dependency";
	}

	static function part(header:String, filter:CDeclarationFilter, ?excludedHeaders:Array<String>,
			?dependencies:Array<String>):HxiInterface
		return HxiParser.parse("part.hxi",
			HxiAudit.canonical(header, "x86_64-linux-gnu", ["tests/ffi"], "audit",
			dependencies == null ? "base" : "rest", null, excludedHeaders, dependencies, "portable-abi64", null, null,
			filter));
}
