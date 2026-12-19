package haxeon.platform.window;

import std.text.TextCursor;


/** Counts successful presentations toward a diagnostic stop. */
class FrameLimit {
	var remaining:Int;
	final accepts:Null<Void->Bool>;

	/** Whether the last counted presentation used up the limit, so the loop should stop. */
	public var reached(default, null):Bool = false;

	/**
	 * A limit of `count` presentations; 0 sets none. `accepts`, when given, decides whether a presentation counts, as the
	 * UI host's capture does until its frame is ready.
	 */
	public function new(count:Int, ?accepts:Void->Bool) {
		remaining = count;
		this.accepts = accepts;
	}

	/** Whether presentations remain to count, so the loop asks for frames even while idle. */
	public function needsFrames():Bool
		return remaining > 0;

	/** Counts a successful presentation, unless `accepts` refuses it. */
	public function presented():Void {
		if (needsFrames() && (accepts == null || accepts()))
			reached = --remaining == 0;
	}

	/** The count `--frames=N` asks for among `arguments`, or 0 without one; throws on a malformed value. */
	public static function fromArguments(arguments:Array<String>):Int {
		var count = 0;
		for (argument in arguments) {
			if (argument != "--frames" && !argument.startsWith("--frames="))
				continue;
			var value = argument.substr("--frames=".length);
			if (allAsciiDigits(value))
				switch Int.parse(value) {
					case Ok(number) if (number > 0):
						count = number;
						continue;
					case _:
				}
			throw new Exception('Invalid --frames argument "$argument". Expected --frames=N with a positive 32-bit integer.');
		}
		return count;
	}

	static function allAsciiDigits(value:String):Bool {
		var cursor = new TextCursor(value);
		if (cursor.atEnd())
			return false;
		cursor.skipWhile(code -> code >= 48 && code <= 57);
		return cursor.atEnd();
	}
}
