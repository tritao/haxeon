# Random numbers

`std.random.Random` is a seeded pseudo-random generator: the same seed gives the same values on every target, so a test,
a simulation or generated content can be reproduced.

```haxe
import std.random.Random;

function main():Int {
	var random = new Random(42);
	var die = random.range(1, 6);
	var deck = [for (card in 0...52) card];
	random.shuffle(deck);
	return die;
}
```

| Call | What it answers |
| --- | --- |
| `new Random(seed)` | a generator whose values follow from `seed` alone |
| `Random.fromEntropy()` | a generator seeded from the clocks and the runtime: different each run |
| `nextInt()` | the next 32 random bits, as an `Int` |
| `float()` | a `Float` from 0 to 1, 1 excluded, with 53 random bits |
| `int(limit)` | an `Int` from 0 to `limit - 1` (`limit` must be positive) |
| `range(min, max)` | an `Int` from `min` to `max`, both included |
| `bool()` | `true` or `false`, each half the time |
| `pick(values)` | one of `values`, each as likely (they must not be empty) |
| `shuffle(values)` | `values` in a random order, in place, each order as likely |

The generator is xoshiro128** (Blackman and Vigna), with its state filled from the seed by splitmix32. It is fast and
passes the usual statistical tests, but it is not for cryptography: a few of its values predict the rest. Haxe's
`Std.random(limit)` stays as Haxe has it, on the runtime's own generator, seeded once per run.

For keys, tokens and anything an attacker must not guess, `std.random.SecureRandom.bytes(count)` reads the operating
system's secure source (`/dev/urandom`, `BCryptGenRandom`). Not on Wasm yet.
