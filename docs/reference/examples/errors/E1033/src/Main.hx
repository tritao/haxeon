enum SaveError {
	Full;
}

class Main {
	static function save(text:String):Result<Int, SaveError>
		return text.byteLength() > 8 ? Err(Full) : Ok(text.byteLength());

	static function main():Void {
		save("notes"); // the Result of save is dropped
	}
}
