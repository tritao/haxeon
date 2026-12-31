package compiler.service;

/**
 * Which lint rules need the compiler's analysis, by what each can be run over: names only, which the lint commands read without
 * a server to ask. `lint.TypedLint` runs them, and a compile server takes them by name.
 */
class TypedLintRules {
	/**
	 * The typed lint rules a server lints in the session of a project's check (`Lint`): those that only read its typed program.
	 * `unreachable` reads each project that owns a file, whole, so a server lints it across projects alone (`CompilerServerProtocol.LintWorkspace`), and the
	 * fixes write files and type them again, so those run in a lint process of their own (`LintMain`).
	 */
	public static final LINT_RULES = [
		"unbound-local",
		"module-namespace",
		"throw-non-exception",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release",
		"shared-mutable-static"
	];

	/**
	 * The typed lint rules that check the projects a workspace lists, each typed whole, and that a server lints over them
	 * (`CompilerServerProtocol.LintWorkspace`).
	 */
	public static final PROJECT_LINT_RULES = LINT_RULES.concat(["unreachable"]);

	/**
	 * The typed lint rules a server lints over files of any project (`CompilerServerProtocol.LintWorkspace`): `PROJECT_LINT_RULES`, and `missing-import`,
	 * which has nothing to say of the projects that type.
	 */
	public static final WORKSPACE_LINT_RULES = PROJECT_LINT_RULES.concat(["missing-import"]);
}
