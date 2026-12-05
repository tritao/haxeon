class DapFunctionProbe { // @formatter:off: the debugger test addresses this file by line
	static function main() {
		var worker = new DapFunctionWorker(), other = new OtherFunctionWorker();
		for (value in 0...4)
			worker.tick(other.tick(value) - 1);
	}
}

class DapFunctionWorker {
	public function new() {}

	public function tick(value:Int):Int {
		return value * 2;
	}
}

class OtherFunctionWorker {
	public function new() {}

	public function tick(value:Int):Int {
		return value + 1;
	}
}
