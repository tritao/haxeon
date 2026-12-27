package haxeon.ui.core;

#if !haxeon_ui_explain_rebuilds
import std.io.Stdio;
#end

/**
	The UI's own checks and cost reports, all off unless a host or a test turns them on with
	`context.diagnose(diagnostics)`. The UI reads no environment of its own: the desktop host parses the process's
	(`UiDiagnostics.parse(Environment.variable)`), and a Wasm module, which has none, runs without them.
 **/
class UiDiagnostics {
	#if !haxeon_ui_explain_rebuilds
	static var warnedExplainRebuilds:Bool = false;
	#end

	/** Each retained layout solve compared with a full one (`HAXEON_UI_VERIFY_LAYOUT=1`). */
	public var verifyLayout:Bool = false;

	/**
		Every this many frames that did work, the retained tree checked against a full build; 0 checks none
		(`HAXEON_UI_VERIFY_RETENTION=N`).
	 **/
	public var verifyRetentionEvery:Int = 0;

	/** Every caller checked to leave component roots to their bodies (`HAXEON_UI_CHECK_COMPONENT_ROOTS=1`). */
	public var checkComponentRoots:Bool = false;

	/**
		Why each component body was built again, by the first field of its description that differs, and where a
		description's equality disagrees with its fields (`HAXEON_UI_EXPLAIN_REBUILDS=1`, `BuildContext.explainRebuilds`).
		Field comparison requires building with `-D haxeon_ui_explain_rebuilds`.
	 **/
	public var explainRebuilds:Bool = false;

	/** A cost line printed for each layout submission (`HAXEON_UI_LAYOUT_COST=1`). */
	public var layoutCost:Bool = false;

	/**
		The render cost lines printed; their counters are the process's, so this covers every context
		(`HAXEON_UI_RENDER_COST=1`).
	 **/
	public var renderCost:Bool = false;

	/** Every diagnostic off. */
	public function new() {}

	/** The diagnostics the variables named above turn on, as `variable` answers them. */
	public static function parse(variable:(String) -> Null<String>):UiDiagnostics {
		var diagnostics = UiDiagnostics();
		diagnostics.verifyLayout = variable("HAXEON_UI_VERIFY_LAYOUT") == "1";
		switch Int.parse(variable("HAXEON_UI_VERIFY_RETENTION") ?? "") {
			case Ok(every) if (every > 0): diagnostics.verifyRetentionEvery = every;
			case _:
		}
		diagnostics.checkComponentRoots = variable("HAXEON_UI_CHECK_COMPONENT_ROOTS") == "1";
		var wantsExplainRebuilds = variable("HAXEON_UI_EXPLAIN_REBUILDS") == "1";
		#if haxeon_ui_explain_rebuilds
		diagnostics.explainRebuilds = wantsExplainRebuilds;
		#else
		if (wantsExplainRebuilds && !warnedExplainRebuilds) {
			warnedExplainRebuilds = true;
			_ = Stdio.stderr()
				.writeText("explain-rebuilds: HAXEON_UI_EXPLAIN_REBUILDS=1 requires compiling with -D haxeon_ui_explain_rebuilds\n");
		}
		#end
		diagnostics.layoutCost = variable("HAXEON_UI_LAYOUT_COST") == "1";
		diagnostics.renderCost = variable("HAXEON_UI_RENDER_COST") == "1";
		return diagnostics;
	}
}
