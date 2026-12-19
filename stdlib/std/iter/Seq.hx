package std.iter;

/**
 * A push-based lazy sequence of values.
 *
 * Intermediate operations (`map`, `filter`, `flatMap`, `take`, `skip`, `takeWhile`, `skipWhile`, `enumerate`, `zip`)
 * compose without allocating intermediate arrays, and terminal operations (`forEach`, `fold`, `reduce`, `find`, `first`,
 * `any`, `all`, `count`, `toArray`, `groupByString`) drive the pipeline and short-circuit early when possible.
 */
class Seq<T> {
	final run:(T -> Bool) -> Void;

	/**
	 * Creates a sequence backed by `run`, which pushes elements to its sink callback until exhausted or until the sink
	 * returns `false`.
	 */
	public function new(@:escaping run:(T -> Bool) -> Void) {
		this.run = run;
	}

	/** A sequence over the elements of `items` in order. */
	public static function from<T>(items:Array<T>):Seq<T> {
		return new Seq((sink) -> {
			for (item in items) {
				if (!sink(item))
					break;
			}
		});
	}

	/** A sequence that obtains a fresh iterator from `iterable` each time it is consumed. */
	public static function fromIterable<T>(iterable:Iterable<T>):Seq<T> {
		return new Seq((sink) -> {
			var iter = iterable.iterator();
			while (iter.hasNext()) {
				if (!sink(iter.next()))
					break;
			}
		});
	}

	/** A single-pass sequence draining `iterator`. */
	public static function fromIterator<T>(iterator:Iterator<T>):Seq<T> {
		return new Seq((sink) -> {
			while (iterator.hasNext()) {
				if (!sink(iterator.next()))
					break;
			}
		});
	}

	/**
	 * A half-open integer range `[start, end)` advancing by `step`.
	 *
	 * Throws if `step == 0`. Produces no elements when `start` is already at or past `end` in the direction of `step`.
	 */
	public static function range(start:Int, end:Int, step:Int = 1):Seq<Int> {
		if (step == 0)
			throw new Exception("Seq.range step cannot be zero");
		if (step > 0) {
			return new Seq((sink) -> {
				var current = start;
				while (current < end) {
					if (!sink(current))
						break;
					current += step;
				}
			});
		}
		return new Seq((sink) -> {
			var current = start;
			while (current > end) {
				if (!sink(current))
					break;
				current += step;
			}
		});
	}

	/** A sequence with no elements. */
	public static function empty<T>():Seq<T> {
		return new Seq((_) -> {});
	}

	/** A sequence containing the single element `value`. */
	public static function of<T>(value:T):Seq<T> {
		return new Seq((sink) -> {
			sink(value);
		});
	}

	/** Transforms each element with `f`. */
	public function map<R>(@:escaping f:T->R):Seq<R> {
		return new Seq((sink) -> {
			run((value) -> sink(f(value)));
		});
	}

	/** Keeps only elements for which `predicate` returns `true`. */
	public function filter(@:escaping predicate:T->Bool):Seq<T> {
		return new Seq((sink) -> {
			run((value) -> predicate(value) ? sink(value) : true);
		});
	}

	/** Maps each element to a sequence with `f` and flattens the results in order. */
	public function flatMap<R>(@:escaping f:T->Seq<R>):Seq<R> {
		return new Seq((sink) -> {
			var stopped = false;
			run((value) -> {
				f(value).run((inner) -> {
					if (!sink(inner)) {
						stopped = true;
						return false;
					}
					return true;
				});
				return !stopped;
			});
		});
	}

	/** Keeps at most the first `count` elements and stops upstream immediately once reached. */
	public function take(count:Int):Seq<T> {
		if (count <= 0)
			return Seq.empty();
		return new Seq((sink) -> {
			var remaining = count;
			run((value) -> {
				remaining--;
				if (!sink(value))
					return false;
				return remaining > 0;
			});
		});
	}

	/** Skips the first `count` elements and yields the rest. */
	public function skip(count:Int):Seq<T> {
		if (count <= 0)
			return this;
		return new Seq((sink) -> {
			var skipped = 0;
			run((value) -> {
				if (skipped < count) {
					skipped++;
					return true;
				}
				return sink(value);
			});
		});
	}

	/** Yields elements while `predicate` returns `true`, stopping at the first element that fails it. */
	public function takeWhile(@:escaping predicate:T->Bool):Seq<T> {
		return new Seq((sink) -> {
			run((value) -> {
				if (!predicate(value))
					return false;
				return sink(value);
			});
		});
	}

	/** Skips elements while `predicate` returns `true`, then yields the first failing element and all remaining ones. */
	public function skipWhile(@:escaping predicate:T->Bool):Seq<T> {
		return new Seq((sink) -> {
			var skipping = true;
			run((value) -> {
				if (skipping) {
					if (predicate(value))
						return true;
					skipping = false;
				}
				return sink(value);
			});
		});
	}

	/** Pairs each element with its zero-based position in the sequence. */
	public function enumerate():Seq<Indexed<T>> {
		return new Seq((sink) -> {
			var index = 0;
			run((value) -> {
				var entry = new Indexed(index, value);
				index++;
				return sink(entry);
			});
		});
	}

	/** Pairs elements of this sequence with elements of `other`, stopping when either source ends. */
	public function zip<U>(other:Array<U>):Seq<Pair<T, U>> {
		return new Seq((sink) -> {
			if (other.length == 0)
				return;
			var index = 0;
			run((value) -> {
				if (index >= other.length)
					return false;
				var pair = new Pair(value, other[index]);
				index++;
				if (!sink(pair))
					return false;
				return index < other.length;
			});
		});
	}

	/** Invokes `action` on each element in order. */
	public function forEach(action:T->Void):Void {
		run((value) -> {
			action(value);
			return true;
		});
	}

	/** Accumulates a value across all elements starting from `initial`. */
	public function fold<R>(initial:R, combine:(R, T) -> R):R {
		var acc = initial;
		run((value) -> {
			acc = combine(acc, value);
			return true;
		});
		return acc;
	}

	/** Reduces elements left-to-right with `combine`, or returns `null` if the sequence is empty. */
	public function reduce(combine:(T, T) -> T):Null<T> {
		var hasValue = false;
		var acc:Null<T> = null;
		run((value) -> {
			if (!hasValue) {
				acc = value;
				hasValue = true;
			} else {
				acc = combine(cast acc, value);
			}
			return true;
		});
		return acc;
	}

	/** Returns the first element for which `predicate` returns `true`, or `null` if none match. */
	public function find(predicate:T->Bool):Null<T> {
		var found:Null<T> = null;
		run((value) -> {
			if (predicate(value)) {
				found = value;
				return false;
			}
			return true;
		});
		return found;
	}

	/** Returns the first element, or `null` if the sequence is empty. */
	public function first():Null<T> {
		var found:Null<T> = null;
		run((value) -> {
			found = value;
			return false;
		});
		return found;
	}

	/** Whether `predicate` returns `true` for at least one element; stops at the first match. */
	public function any(predicate:T->Bool):Bool {
		var matched = false;
		run((value) -> {
			if (predicate(value)) {
				matched = true;
				return false;
			}
			return true;
		});
		return matched;
	}

	/** Whether `predicate` returns `true` for every element (vacuously `true` when empty); stops at the first failure. */
	public function all(predicate:T->Bool):Bool {
		var matched = true;
		run((value) -> {
			if (!predicate(value)) {
				matched = false;
				return false;
			}
			return true;
		});
		return matched;
	}

	/** Counts all elements, or only those matching `predicate` when provided. */
	public function count(?predicate:T->Bool):Int {
		var total = 0;
		if (predicate == null) {
			run((_) -> {
				total++;
				return true;
			});
		} else {
			final test = predicate;
			run((value) -> {
				if (test(value))
					total++;
				return true;
			});
		}
		return total;
	}

	/** Collects all elements into a new array. */
	public function toArray():Array<T> {
		var result:Array<T> = [];
		run((value) -> {
			result.push(value);
			return true;
		});
		return result;
	}

	/** Groups elements into arrays keyed by `keyOf(element)`. */
	public function groupByString(keyOf:T->String):Map<String, Array<T>> {
		var groups:Map<String, Array<T>> = new Map();
		run((value) -> {
			var key = keyOf(value);
			var bucket = groups.get(key);
			if (bucket == null) {
				bucket = [value];
				groups.set(key, bucket);
			} else {
				bucket.push(value);
			}
			return true;
		});
		return groups;
	}
}

/** An element paired with its zero-based position, as yielded by `Seq.enumerate`. */
class Indexed<T> {
	/** Zero-based position in the sequence. */
	public final index:Int;

	/** The element at `index`. */
	public final value:T;

	/** Creates an indexed element pair. */
	public function new(index:Int, value:T) {
		this.index = index;
		this.value = value;
	}
}

/** A pair of elements from two zipped sequences, as yielded by `Seq.zip`. */
class Pair<L, R> {
	/** The element from the left sequence. */
	public final left:L;

	/** The element from the right sequence. */
	public final right:R;

	/** Creates a left/right pair. */
	public function new(left:L, right:R) {
		this.left = left;
		this.right = right;
	}
}
