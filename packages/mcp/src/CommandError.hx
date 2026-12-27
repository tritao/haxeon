package haxeon.mcp;

/** Why a command refused: a stable `code` for programs, and a `message` for people. */
@:wire struct CommandError {
	public final code:String;
	public final message:String;
	public final details:Null<String> = null;

	/** What a caller over JSON reads, such as `unknown_occurrence: No occurrence "arm"`. */
	public function toString():String
		return details == null ? '$code: $message' : '$code: $message ($details)';
}
