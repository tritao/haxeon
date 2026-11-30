import std.thread.Channel;
import std.thread.Thread;

// std.thread.Channel: values passed between threads in order, a bounded channel's back-pressure, close and timeouts.
function main():Int {
	var channel = new Channel<Int>();
	var producer = Thread.spawn("producer", () -> {
		for (value in 0...100)
			channel.send(value).unwrap();
		channel.close();
		return 0;
	});
	var total = 0, count = 0;
	while (true)
		switch channel.receive() {
			case Ok(value):
				if (value != count)
					return 1;
				total += value;
				count++;
			case Err(Closed):
				break;
			case Err(_):
				return 2;
		}
	producer.join();
	if (count != 100 || total != 4950 || !channel.send(1).match(Err(Closed)))
		return 3;

	var bounded = new Channel<String>(2);
	if (!bounded.trySend("a").isOk() || !bounded.trySend("b").isOk() || !bounded.trySend("c").match(Err(Full)))
		return 4;
	if (bounded.length() != 2 || bounded.tryReceive().unwrap() != "a")
		return 5;
	// A sender waits while full, and goes on once a value is taken.
	bounded.send("c").unwrap();
	var consumer = Thread.spawn("consumer", () -> {
		var taken = [];
		for (_ in 0...3)
			taken.push(bounded.receive().unwrap());
		return taken.join("");
	});
	bounded.send("d").unwrap();
	if (consumer.join() != "bcd")
		return 6;
	if (!bounded.tryReceive().match(Err(Empty)) || !bounded.receive(0.01).match(Err(TimedOut)))
		return 7;
	bounded.close();
	return bounded.receive(1).match(Err(Closed)) ? 42 : 8;
}
