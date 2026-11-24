package haxeon.platform;

/** Counts successful presentations toward a diagnostic stop. */
class FrameLimit {
	var remaining:Int;
	final accepts:Null<Void->Bool>;

	public var reached(default, null):Bool = false;

	public function new(count:Int, ?accepts:Void->Bool) {
		remaining = count;
		this.accepts = accepts;
	}

	public function needsFrames():Bool
		return remaining > 0;

	public function presented():Void {
		if (needsFrames() && (accepts == null || accepts()))
			reached = --remaining == 0;
	}

	public static function fromArguments(arguments:Array<String>):Int {
		var count = 0;
		for (argument in arguments) {
			if (argument != "--frames" && !StringTools.startsWith(argument, "--frames="))
				continue;
			var value = argument.substr("--frames=".length);
			if (value.length > 0 && !~/[^0-9]/.match(value)) {
				var number = Std.parseFloat(value);
				if (number > 0 && number <= 2147483647.0) {
					count = Std.int(number);
					continue;
				}
			}
			throw 'Invalid --frames argument "$argument". Expected --frames=N with a positive 32-bit integer.';
		}
		return count;
	}
}
