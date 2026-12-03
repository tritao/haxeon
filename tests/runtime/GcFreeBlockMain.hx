class GcFreeBlockMain {
	static function main():Void {
		var status = Sys.command("bash", ["tests/integration/test-gc-free-block.sh"]);
		if (status != 0)
			Sys.exit(status);
	}
}
