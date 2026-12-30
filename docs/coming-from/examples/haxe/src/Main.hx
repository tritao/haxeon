class Main {
	static function main():Void {
		final milliseconds = Duration.toMilliseconds(3);
		#if verbose
		say("Duration:");
		#end
		say('$milliseconds ms');
	}

	static function say(line:String):Void {
		#if haxeon
		println(line);
		#else
		Sys.println(line);
		#end
	}
}
