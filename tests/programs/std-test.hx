// std.test's runner and expectations, run directly: a failed expectation fails its test and lets it go on, a throw fails it,
// the next test runs either way, and a check outside a run throws instead.
import std.Exception;
import std.test.Expect;
import std.test.TestCase;
import std.test.TestRun;

function main():Int {
	var reached = 0;
	var tests = [new TestCase("passes", () -> {
		Expect.equal(1 + 1, 2);
		Expect.that(true);
		Expect.near(1.0, 1.0 + 1e-9);
		Expect.near(10.0, 10.2, 0.25, "within range");
		Expect.near(Math.POSITIVE_INFINITY, Math.POSITIVE_INFINITY);
		Expect.equal(Expect.ok((Ok(3):Result<Int, String>)) ?? -1, 3);
		Expect.equal(Expect.err((Err("bad"):Result<Int, String>)) ?? "", "bad");
		Expect.that(Expect.throws(() -> throw new Exception("boom")) != null);
	}),
		new TestCase("fails twice", () -> {
		Expect.equal(2 + 2, 5);
		reached++;
		Expect.that(false, "second failure");
		reached++;
	}),
		new TestCase("near failures", () -> {
		Expect.near(1.0, 2.0, 0.5, "distance");
		Expect.near(Math.NaN, 0.0);
		Expect.near(Math.NaN, Math.NaN);
		Expect.near(Math.POSITIVE_INFINITY, 1.0);
		Expect.near(1.0, 1.0, -0.1);
		Expect.near(1.0, 1.0, Math.NaN);
	}),
		new TestCase("throws", () -> throw new Exception("broken")),
		new TestCase("after", () -> reached++)];
	if (TestRun.run(tests) != 1 || reached != 3)
		return 1;
	if (TestRun.run([tests[0], tests[4]]) != 0 || TestRun.run(tests, "pass") != 0)
		return 2;
	if (TestRun.run([tests[2]]) != 1)
		return 4;
	var outside = false;
	try
		Expect.that(false)
	catch (_:Exception)
		outside = true;
	return outside ? 42 : 3;
}
