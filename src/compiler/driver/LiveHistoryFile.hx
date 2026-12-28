package compiler.driver;

import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;

/**
 * The history of a live module recorded beside it (`<output>.live.state`, written by `CompilerSession.recordLiveState`), as the CLI
 * asks for it. Apart from the session, whose whole compiler would otherwise be in the CLI's bytecode, which every command loads.
 */
class LiveHistoryFile {
	/**
	 * Whether the history of the module published at `output` is recorded beside it, for a later session to resume. Until then only
	 * the session that published it can patch it. It does not say that a given compiler resumes it.
	 */
	public static function isRecorded(output:String):Bool {
		var state = output + ".live.state", marker = output + ".live.full";
		if (!FileSystem.exists(state) || !FileSystem.exists(marker))
			return false;
		// The history is megabytes; its key, which starts with the marker (`CompilerSession.liveStateKey`), is its first line.
		var expected = Bytes.ofString(File.getContent(marker) + " ");
		if (FileSystem.stat(state).size < expected.length)
			return false;
		var input = File.read(state, true);
		var read = try input.read(expected.length) catch (error:haxe.Exception) {
			input.close();
			throw error;
		}
		input.close();
		return read.compare(expected) == 0;
	}
}
