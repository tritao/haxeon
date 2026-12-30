import std.memory.Collector;
import std.process.Environment;
import std.thread.Channel;
import std.thread.Thread;

/**
 * Stress for GC threads that start and hand values over through channels while collections run: each worker captures its
 * own data and sums what it receives, so a lost closure or a corrupted queue shows up as a wrong total or a crash. It
 * exercises the path of the thread-start fix (upstream e51e7b1) but does not reproduce its race on demand, which needs a
 * collection at an exact point; it did not fail on the VM before that fix.
 */
class GcThreadHandoffMain {
	static function churn(n:Int):Int {
		var keep = 0;
		for (i in 0...n) {
			var a = [for (j in 0...16) {
				v: j + i
			}];
			keep += a[i % 16].v;
		}
		return keep;
	}

	static function main():Void {
		var results = new Channel<Int>();
		var work = new Channel<Array<Int>>();
		var threads = 16, items = 400;
		for (t in 0...threads) {
			var captured = [for (k in 0...64) t * 1000 + k];
			Thread.spawn("test", () -> {
				churn(200);
				var sum = 0;
				while (true)
					switch work.receive() {
						case Ok(item):
							sum += item[0] + captured[0] - t * 1000;
							churn(5);
						case Err(_):
							break;
					}
				results.send(sum).unwrap();
			});
			Collector.collectFully();
		}
		var expected = 0;
		for (i in 0...items) {
			work.send([i]).unwrap();
			expected += i;
			if (i % 50 == 0)
				Collector.collectFully();
		}
		work.close();
		var total = 0;
		for (_ in 0...threads)
			total += results.receive().unwrap();
		if (total != expected) {
			println('FAIL: workers summed $total instead of $expected');
			Environment.exit(1);
		}
		println("PASS: GC threads start and hand values over through channels while collections run");
	}
}
