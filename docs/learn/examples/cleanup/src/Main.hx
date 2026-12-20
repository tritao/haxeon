class Session implements Disposable {
	public function new() {
		println("open");
	}

	public function dispose():Void {
		println("close");
	}
}

function work():String {
	defer println("leave");
	scoped var session = new Session();
	defer println("finish");
	return "done";
}

function main():Void {
	println(work());
}
