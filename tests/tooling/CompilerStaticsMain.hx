import lint.LintCommand;

/**
 * The compiler keeps no state in statics that one compile could leave for the next, or two compiles could share: a compile server runs
 * one compile after another in one process. Every static in `src/compiler` that can change is either moved into the compile's own
 * objects or says why it may be shared with `@:processWide("reason")` or `@:threadScoped("reason")`: the lint rule
 * `shared-mutable-static` (SharedMutableStatics), which says what can change, holds `src/compiler` to that.
 */
class CompilerStaticsMain {
	static function main():Void {
		if (LintCommand.run(["--only", "shared-mutable-static", "src/compiler"]) != 0)
			throw "compiler statics can keep state across compiles without saying why";
		Sys.println("PASS: every compiler static that can change is process-wide by design, and says why");
	}
}
