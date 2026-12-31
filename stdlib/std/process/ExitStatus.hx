package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
/** How a child ended. */
enum ExitStatus {
	/** It exited with `code`: 0 for success, by convention. On Windows every child ends this way. */
	Exited(code:Int);

	/** A signal ended it (POSIX), such as 15 for SIGTERM after `terminate` or 9 for SIGKILL after `kill`. */
	Signaled(signal:Int);

	/** Whether it exited with code 0. */
	public function succeeded():Bool
		return this.match(Exited(0));

	/** The code a shell reports: the exit code, or 128 plus the signal's number when a signal ended it. */
	public function exitCode():Int
		return switch this {
			case Exited(code): code;
			case Signaled(signal): 128 + signal;
		}

	/** How it ended, in a few words: `"exit code 1"`, `"signal 9 (SIGKILL)"`; a signal without a name is only its number. */
	public function describe():String
		return switch this {
			case Exited(code): 'exit code $code';
			case Signaled(signal):
				var name = signalName(signal);
				name == null ? 'signal $signal' : 'signal $signal ($name)';
		}

	/** The name of a signal whose number POSIX fixes (Linux and macOS agree on these), or null. */
	static function signalName(signal:Int):Null<String>
		return switch signal {
			case 1: "SIGHUP";
			case 2: "SIGINT";
			case 3: "SIGQUIT";
			case 4: "SIGILL";
			case 6: "SIGABRT";
			case 8: "SIGFPE";
			case 9: "SIGKILL";
			case 11: "SIGSEGV";
			case 13: "SIGPIPE";
			case 14: "SIGALRM";
			case 15: "SIGTERM";
			case _: null;
		}
}
