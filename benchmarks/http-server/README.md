# HTTP server benchmark

How fast `haxeon-http`'s `HttpServer` answers, against NativeKit's C API (what Haxe adds to it) and against the HTTP servers
of other runtimes. NativeKit's server is libuv and llhttp behind an event queue
([its ADR 0020](../../vendor/nativekit/docs/decisions/0020-native-io-loop-and-http-server.md)).

```sh
python3 benchmarks/http-server/run.py                                         # everything, about 10 minutes
python3 benchmarks/http-server/run.py --targets nativekit-c,haxeon-aot --workloads plaintext,json --rounds 5
python3 benchmarks/http-server/run.py --compare before=/tmp/kept/http-server-bench    # beside a server built earlier
python3 benchmarks/http-server/run.py --targets nativekit-c,haxeon-aot,rust --workloads plaintext,json \
    --server-cpus 12-15 --workers 4 --driver-cpus 0-11 --driver-threads 12 --connections 1024      # four cores for a server
```

It needs Linux, `taskset`, a C++20 compiler, CMake and, for Haxeon's targets, `scripts/build-native.sh` done. A target whose
tools are missing is skipped with the reason. Tools are taken from `.tools/`, or else from `PATH`; Go, Zig and Nim install with
`benchmarks/compile-speed/install-toolchains.sh go zig nim`, and Java must be 21 or later. Everything it builds goes to `build/`.
The Rust server downloads hyper, at the versions `Cargo.lock` pins, the first time.

The website's figures come from `--json` and `to-site.py`, and `.github/workflows/http-server.yml` makes such a run on a
hosted runner:

```sh
python3 benchmarks/http-server/run.py --rounds 3 --seconds 1 --warmup 4 --json out/http-server.json
python3 benchmarks/http-server/to-site.py --label "the machine it ran on"
```

## Method

- **One core each.** `taskset` pins the server, all its threads included, to one fast core, and the driver to another.
  NativeKit's server has two threads, the I/O loop and the program's; here they share that core.
- **`--workers N`** gives a server N cores: N processes on one port for NativeKit's servers (`HttpServerOptions.reusePort`,
  `NK_HTTP_SERVER_REUSE_PORT`) and for Nim's, `node:cluster` for Node, a runtime of N threads for hyper, `GOMAXPROCS=N` for Go
  and N carrier threads for Java; Zig's threads and Kestrel use the CPUs they are given, Kestrel with the server collector. `--server-cpus` names the CPUs. CPU time and RSS are the sum of all processes.
- **`driver.cpp`** is an epoll thread, or `--driver-threads N` of them that share the connections evenly and start together. The
  tables' `busiest driver thread` tells whether the driver was the limit: it is not while that is well below 1. Each connection has one request in flight. It compares every answer's status and body
  with what it expects and fails the round on the first wrong one; a file's bytes are compared once, outside the timing.
- **Fresh server for each workload and round.** Rounds are the outer loop, so a change in the machine's load falls on every
  target alike. Tables show medians, and `min-max` of the rates.
- **Warm-up matters for a JIT.** A fresh server on one core is still compiling after a second: Java answered 26,000 `plaintext`
  requests a second after 0.3 s of warm-up and 92,000 after 6 s. The default 0.7 s is enough for the ahead-of-time servers;
  use `--warmup 4` or more to compare the others.
- **Load** runs for a warm-up, then the measured time. **CPU µs/req** is the server's user and system time in `/proc` over
  the measured time. **RSS** is read with the connections open; peaks are `VmHWM`, reset before the transfer. MiB/s is one
  connection's.
- **`of C`** is the rate against `nativekit-c`, which links the same `libnativekit.so` as the Haxeon servers.

| Workload | What it does |
|---|---|
| `plaintext` | `GET /plaintext`, 13 bytes, 256 keep-alive connections |
| `json` | `GET /json?name=haxeon` with three request headers: decodes a query value, reads a header, encodes a record |
| `upload` | `POST /upload` of 32 MiB, streamed; the server sums the bytes in its own language and answers the sum |
| `file` | `GET /file` of 32 MiB, whole and then its middle half by `Range` |
| `sse_mixed` | 500 idle Server-Sent Events watchers beside 250 connections on `/plaintext` |

| Target | Server |
|---|---|
| `nativekit-c` | C++ on `nk_http_server`, over a shared `libnativekit.so` that `run.py` builds as CMake's Release |
| `haxeon-aot` | `HttpServer`, `haxeon build --build-mode=release` |
| `haxeon-aot-async` | the same server, its handler an `async` one given to `onRequestAsync` |
| `haxeon-jit` | the same program's release bytecode on the HashLink JIT |
| `node` | Node 22 `node:http`: libuv and llhttp too; `node:cluster` with several workers |
| `rust` | hyper 1 on tokio's current-thread runtime, or its multi-thread one with several workers |
| `go` | `net/http`, a goroutine for each connection; `http.ServeContent` for the file |
| `zig` | `std.http.Server` over `std.Io.Threaded`, a thread for each connection, `-OReleaseFast` |
| `nim` | `std/asynchttpserver`, `-d:release --mm:orc`. It has no streaming request body: an upload is held whole in memory |
| `java` | the JDK's `com.sun.net.httpserver` with a virtual thread for each request |
| `dotnet` | Kestrel, ASP.NET Core 9 minimal API |
| `dart-aot`, `dart-jit` | `dart:io` `HttpServer`, Dart 3.13 |
| `python` | Python 3.12 `http.server`, a thread for each connection |

NativeKit is linked statically into the `haxeon-aot` executable; `nativekit-c` and `haxeon-jit` use the shared build of the
same sources. Two settings differ from a server's defaults, where the default would fail the driver or measure something
else: Java keeps more than its 200 idle connections and sets `TCP_NODELAY`, and Zig sets `TCP_NODELAY` and gives its threads
no 256 KiB signal stack. Nim's limit on a body is raised from 8 MiB.


## Results

The current figures, for every target, are on the website's [benchmarks page](../../site/src/pages/benchmarks.astro), from
`site/src/data/http-server.json`. The tables below are the history of the changes they measured; they predate the Go, Zig, Nim
and Java servers.

2026-12-28, Intel Core i5-13600K (server on CPU 2, driver on CPU 4, both performance cores), Linux 6.8. `plaintext`, `json` and
`sse_mixed` are medians of 8 rounds of `--seconds 1 --warmup 0.5`, with NativeKit's faster server
([below](#nativekits-server-before-and-after)). Other work was running on the machine, so read the ranges too. The rows of Dart
and Python, and the `upload` and `file` tables, are from an earlier 3-round run the same day; NativeKit's change moved
neither transfer (10 rounds, before and after interleaved).

The `json` rows of `haxeon-aot` and `haxeon-jit` are from before [a header stopped costing a native call](#json-before-and-after),
which made them about a fifth and a third faster, and from before [the encoder's change](#json-the-encoder-before-and-after).

### `plaintext`: 256 keep-alive connections

| target | req/s | min-max | of C | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `nativekit-c` | 250,732 | 207,952-262,208 | 100% | 0.97 | 1.38 | 2.28 | 3.94 | 13.3 |
| `haxeon-aot` | 233,294 | 217,840-236,980 | 93% | 1.06 | 1.28 | 1.89 | 4.22 | 81.3 |
| `haxeon-jit` | 221,364 | 212,894-226,192 | 88% | 1.12 | 1.31 | 2.65 | 4.42 | 82.4 |
| `node` | 129,208 | 107,048-130,948 | 52% | 1.87 | 2.42 | 5.00 | 7.66 | 81.2 |
| `rust` | 266,403 | 213,815-290,539 | 106% | 0.93 | 1.07 | 1.29 | 3.65 | 5.0 |
| `dotnet` | 134,173 | 113,383-139,554 | 54% | 1.85 | 2.97 | 5.15 | 7.23 | 75.0 |
| `dart-aot` | 64,433 | 57,704-66,434 | 26% | 3.99 | 4.39 | 5.22 | 15.52 | 16.4 |
| `dart-jit` | 62,604 | 62,444-65,057 | 25% | 4.02 | 5.82 | 7.99 | 15.70 | 77.3 |
| `python` | 39,236 | 37,999-39,938 | 16% | 4.47 | 5.36 | 6.68 | 25.49 | 26.8 |

### `json`: 256 keep-alive connections

| target | req/s | min-max | of C | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `nativekit-c` | 233,409 | 200,238-258,451 | 100% | 1.00 | 1.70 | 4.00 | 4.13 | 13.4 |
| `haxeon-aot` | 173,552 | 145,440-179,323 | 74% | 1.42 | 1.79 | 2.71 | 5.67 | 82.2 |
| `haxeon-jit` | 158,844 | 128,449-163,373 | 68% | 1.55 | 1.97 | 4.09 | 6.14 | 83.3 |
| `node` | 116,736 | 83,103-120,483 | 50% | 2.07 | 2.85 | 5.47 | 8.37 | 80.8 |
| `rust` | 261,182 | 185,911-275,879 | 112% | 0.95 | 1.08 | 1.21 | 3.81 | 5.2 |
| `dotnet` | 109,718 | 83,141-118,359 | 47% | 2.22 | 4.44 | 6.87 | 8.70 | 79.6 |
| `dart-aot` | 54,268 | 53,589-55,842 | 23% | 4.70 | 5.20 | 7.24 | 18.43 | 18.9 |
| `dart-jit` | 54,843 | 42,830-55,022 | 23% | 4.51 | 5.42 | 8.89 | 18.23 | 77.2 |
| `python` | 25,637 | 25,266-26,130 | 11% | 5.99 | 7.72 | 9.63 | 39.19 | 27.5 |

### `upload`: POST of 32 MiB

| target | MiB/s | peak RSS MiB | growth MiB |
|---|---:|---:|---:|
| `nativekit-c` | 1,533 | 12.7 | 0.2 |
| `haxeon-aot` | 1,026 | 79.3 | 64.5 |
| `haxeon-jit` | 562 | 80.6 | 64.3 |
| `node` | 662 | 96.1 | 42.3 |
| `rust` | 2,997 | 3.4 | 1.4 |
| `dotnet` | 1,125 | 61.2 | 13.0 |
| `dart-aot` | 452 | 43.6 | 36.9 |
| `dart-jit` | 467 | 202.4 | 153.2 |
| `python` | 455 | 19.8 | 0.2 |

### `file`: 32 MiB file, whole and half of it by Range

| target | 200 MiB/s | 206 MiB/s | peak RSS MiB | growth MiB |
|---|---:|---:|---:|---:|
| `nativekit-c` | 2,197 | 2,212 | 12.7 | 0.2 |
| `haxeon-aot` | 2,183 | 2,204 | 15.1 | 0.3 |
| `haxeon-jit` | 2,120 | 2,187 | 16.8 | 0.5 |
| `node` | 2,068 | 2,377 | 99.5 | 45.7 |
| `rust` | 2,432 | 2,504 | 4.0 | 1.8 |
| `dotnet` | 2,708 | 1,958 | 69.8 | 21.4 |
| `dart-aot` | 2,352 | 2,362 | 11.7 | 5.0 |
| `dart-jit` | 1,761 | 1,606 | 78.5 | 29.4 |
| `python` | 9,571 | 9,955 | 19.6 | 0.0 |

### `sse_mixed`: 500 idle SSE watchers, 250 keep-alive connections on /plaintext

| target | req/s | min-max | of C | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB | KiB/SSE conn |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `nativekit-c` | 253,230 | 239,044-259,829 | 100% | 0.93 | 1.17 | 2.05 | 3.85 | 14.5 | 2.9 |
| `haxeon-aot` | 232,878 | 223,447-238,039 | 92% | 1.04 | 1.29 | 1.84 | 4.23 | 82.9 | 4.0 |
| `haxeon-jit` | 221,402 | 209,308-226,762 | 87% | 1.10 | 1.31 | 2.24 | 4.45 | 84.0 | 3.9 |
| `node` | 131,362 | 116,476-138,102 | 52% | 1.82 | 2.17 | 3.98 | 7.56 | 99.2 | 26.6 |
| `rust` | 275,900 | 231,348-286,117 | 109% | 0.86 | 1.26 | 1.28 | 3.61 | 10.5 | 11.7 |
| `dotnet` | 134,502 | 130,382-141,208 | 53% | 1.86 | 2.65 | 3.84 | 7.25 | 77.4 | 36.4 |
| `dart-aot` | 64,652 | 63,426-64,732 | 26% | 3.90 | 4.18 | 4.47 | 15.47 | 43.6 | 23.0 |
| `dart-jit` | 66,620 | 59,507-67,008 | 26% | 3.79 | 4.15 | 4.99 | 15.01 | 98.9 | 33.4 |
| `python` | 40,741 | 40,387-40,884 | 16% | 4.74 | 5.41 | 6.10 | 24.55 | 43.1 | 33.0 |

What stands out:

- **Haxe's share is visible now that C's is smaller**: 7% of C's rate (AOT) and 12% (JIT) for `plaintext`, 26% and 32% for `json`,
  of which about half [is gone since](#json-before-and-after).
- **Haxeon is ahead of Node**, on the same libuv and llhttp, by 1.8 times for `plaintext` and 1.5 times for `json` (AOT). NativeKit's
  server is at 94% of hyper for `plaintext`, 89% for `json` and 92% for `sse_mixed`; it was at about 55%.
- **Memory.** An idle SSE connection costs 4 KiB, against 12 (hyper) to 36 (Kestrel). The 65 MiB more than C's that Haxeon
  has after load is garbage: the collector does not run before 64 MiB of allocation. A program that would rather collect
  sooner calls `std.memory.Collector.setMinimumTriggerBytes`.
- **Upload** measures the program's loop over the bytes as much as the server. Files never pass through the program, so all
  three NativeKit servers are alike.
- **Python's file rate** is one `sendfile` for the whole file on the connection's own thread. NativeKit goes through libuv's
  thread pool every 256 KiB.

With a second core for the server (`--server-cpus 2,6`, 5 rounds):

| target | `plaintext` req/s | p99 ms | `json` req/s | p99 ms |
|---|---:|---:|---:|---:|
| `nativekit-c` | 272,318 | 1.14 | 255,912 | 1.32 |
| `haxeon-aot` | 214,938 | 2.28 | 177,405 | 2.46 |
| `haxeon-jit` | 227,144 | 1.43 | 161,849 | 2.67 |
| `nativekit-c, before` | 159,457 | 2.12 | 147,865 | 2.43 |
| `haxeon-aot, before` | 158,429 | 1.98 | 138,952 | 2.88 |

That is no more than a tenth above one core, and the server used about one core of CPU time: its two threads mostly take turns,
as they did before. 272,000 a second is also near the most this driver has reached (291,000, from hyper). An earlier run gave
the old servers more from the second core (193,000 for `nativekit-c`), so this depends on where the kernel puts the threads.

## NativeKit's server, before and after

The servers built before NativeKit's change, interleaved with those after (8 rounds, one core):

| | before | after | change | CPU µs/req, before | after |
|---|---:|---:|---:|---:|---:|
| `plaintext`, C | 149,797 | 250,732 | +67% | 6.53 | 3.94 |
| `plaintext`, AOT | 148,951 | 233,294 | +57% | 6.59 | 4.22 |
| `plaintext`, JIT | 140,005 | 221,364 | +58% | 6.80 | 4.42 |
| `json`, C | 145,597 | 233,409 | +60% | 6.76 | 4.13 |
| `json`, AOT | 132,650 | 173,552 | +31% | 7.45 | 5.67 |
| `json`, JIT | 120,740 | 158,844 | +32% | 8.11 | 6.14 |
| `sse_mixed`, C | 148,360 | 253,230 | +71% | 6.63 | 3.85 |
| `sse_mixed`, AOT | 147,691 | 232,878 | +58% | 6.69 | 4.23 |
| `sse_mixed`, JIT | 146,421 | 221,402 | +51% | 6.77 | 4.45 |

Before, each request took about three `write` calls and a context switch: every event woke the program's thread, which
answered one request and slept again. Now a batch of requests shares a wake-up, and the server makes about one `read`
and one `write` for each. In a sampling profile of `plaintext`, about three quarters of the C server's time is in system calls.
[ADR 0020](../../vendor/nativekit/docs/decisions/0020-native-io-loop-and-http-server.md) has the rules.

For `json`, AOT's CPU time beyond C's was 1.5 µs a request. [The next section](#json-before-and-after) has the cause of half of it.

**A server no longer slows as it runs.** One `nativekit-c` process, `plaintext`:

| | fresh | over 34 s | after | requests by then |
|---|---:|---:|---:|---:|
| before | 155,538 | 120,995 | 122,836 | 4.7 million |
| after | 251,626 | 221,801 | 243,869 | 8.6 million |

## `json`, before and after

The servers built before the change below, interleaved with those after (8 rounds for `json`, 6 for the others, one core,
`nativekit-c` in the same rounds). The machine was busier than for the tables above, so compare within this table only:

| | before | after | change | CPU µs/req, before | after | C's |
|---|---:|---:|---:|---:|---:|---:|
| `json`, AOT | 148,782 | 180,621 | +21% | 6.52 | 5.42 | 4.53 |
| `json`, JIT | 122,372 | 166,047 | +36% | 8.11 | 5.81 | 4.53 |
| `plaintext`, AOT | 215,675 | 212,393 | -2% | 4.41 | 4.46 | 4.40 |
| `plaintext`, JIT | 202,416 | 197,177 | -3% | 4.69 | 4.71 | 4.40 |

`json`'s fastest rounds were 177,425 before and 206,464 after (AOT), 160,284 and 189,299 (JIT), and 249,110 for C. In a
quieter run with AOT alone it was 172,748 before (5.71 µs) and 198,135 after (5.05 µs), against 238,344 for C (4.14 µs).
`plaintext`'s differences are within what rounds differ by. `sse_mixed` ran too, but its rounds ranged from 29,000 to 223,000 on
the busy machine and show nothing either way; its requests are `plaintext`'s.

In a sampling profile of the AOT server, **10% of all samples, about a quarter of the program thread's, were in one call**:
`headerValue` asking NativeKit for a header. A native function with a `String` parameter is not called directly as one with
numbers is: each call finds the symbol by its name, parses its signature, boxes the arguments and goes through libffi. That
costs far more than comparing three header names. What changed:

1. **`headerValue` and `headers` read the copied header table in Haxe**, without a native call. The table's layout is now part of
   NativeKit's documented C API, with a test on each side. `headerValue` is 1% of the samples.
2. **`HttpServerRequest.queryValue(name)`** finds and decodes one query value, copying only what it returns. The benchmark's
   server had its own loop for that, over a copy of the query; it now calls this, so `json`'s "after" includes it.
3. **`query` is made when asked for**, like `headers`.

What `json` still cost beyond `plaintext` was mostly `std.json`'s encoder, about 0.4 µs a request, and its garbage. AOT was at
about 85% of C; the aim of 215,000 a second was not reached.

## `json`: the encoder, before and after

`std.json` now escapes texts and formats numbers in the buffer they go to ([the encoder alone](../json/README.md): the benchmark's
record takes 145 ns instead of 322 ahead of time, 149 instead of 508 on the JIT). The servers built before that and before the
runtime's natives told the collector of their stores, interleaved with those after; medians of 8 rounds of `--seconds 1 --warmup 0.5`,
load average 10 from other work:

| | req/s | min-max | of C | p50 ms | p99 ms | CPU µs/req |
|---|---:|---:|---:|---:|---:|---:|
| C | 226,155 | 166,945-241,556 | 100% | 1.04 | 3.15 | 4.29 |
| AOT, before | 174,775 | 147,704-204,699 | 77% | 1.34 | 4.66 | 5.41 |
| AOT, after | 196,624 | 157,249-203,591 | 87% | 1.23 | 4.26 | 4.89 |
| JIT, before | 174,478 | 160,580-180,615 | 77% | 1.36 | 4.38 | 5.43 |
| JIT, after | 181,056 | 154,542-194,929 | 80% | 1.29 | 4.50 | 5.25 |

The machine was too busy for the exact size of the gain. Comparing each round with its neighbour, the median CPU time a request fell
by 9% (AOT) and 6% (JIT); the least of any round went from 4.89 to 4.69 µs and from 5.26 to 4.93. AOT's fastest round was no faster
than before. Eight more rounds at a load of 13, where C itself ranged from 97,000 to 214,000 a second, had AOT 6% and the JIT 2% lower
in CPU time, and the JIT's throughput 2% lower round by round.

## `onRequestAsync`, before and after

A handler that may `await`, but answers without waiting. Before, the server made a promise, a supervisor and closures for each
request. Now it makes nothing that `onRequest` does not: an `async` function that ends without waiting answers a future that all
such calls share, and one supervisor serves request after request while none leaves anything behind
([ASYNC.md](../../docs/reference/ASYNC.md#what-a-call-allocates)). What the AOT server allocates for a `plaintext` request:

| | objects, before | after | bytes, before | after |
|---|---:|---:|---:|---:|
| `onRequest` | 15 | 15 | 784 | 784 |
| `onRequestAsync` | 35 | 15 | 1,408 | 784 |

`plaintext`, AOT, the servers built before and after interleaved; medians of 16 rounds of `--seconds 1 --warmup 0.4`:

| | req/s, before | after | CPU µs/req, before | after |
|---|---:|---:|---:|---:|
| `onRequest` | 225,643 | 224,574 | 4.28 | 4.26 |
| `onRequestAsync` | 209,933 | 223,272 | 4.56 | 4.24 |

Other work was running, with rounds as low as 28,753 a second, so read the medians as showing that the two are level, not which
is ahead. `HttpWebSocket.sendText` with room to send went from 4 objects and 160 bytes to 2 and 64, which are the text's UTF-8.

## The request head, before and after

A request used to be decoded by `nk_http_server_event_request` into a record, and its target, client address and header table
then copied one by one. NativeKit now documents the event's payload, which holds all of them (`nk_http_server_request_head`),
so `HttpServer` copies it once and a request reads what it is asked for from its copy: the method, flags and port without an
object, the path without the target's query. A text reply lends NativeKit the text's own bytes instead of a copy, the pump no
longer makes a `Delivery` for each server event, and `poll` takes no lock when nothing was posted. What the AOT server
allocates for a request:

| | objects, before | after | bytes, before | after |
|---|---:|---:|---:|---:|
| `plaintext` | 15 | 6 | 816 | 504 |
| `json` | 29 | 20 | 1,456 | 1,072 |

i5-13600K, one core, the servers built before and after interleaved with `nativekit-c`; medians of 24 rounds of `--seconds 1
--warmup 0.5`, with other work running on the machine:

| | req/s, before | after | C | CPU µs/req, before | after | C's | p99 ms, before | after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `plaintext` | 219,874 | 225,158 | 235,650 | 4.24 | 4.22 | 4.07 | 4.05 | 3.81 |
| `json` | 190,208 | 198,628 | 225,252 | 4.95 | 4.79 | 4.17 | 4.51 | 4.31 |

Comparing each round with its neighbour, the median CPU time a request fell by 2% for `plaintext` and 1% for `json`: fewer
objects bought little time, and `json` is still 17% over C's CPU time, in the encoder and the texts the handler asks for.

## Several cores

One server on 1, 4 and 8 efficiency cores (CPUs 12 to 19, which have no hyper-threads), 1,024 connections, a driver of 12
threads on the performance cores, medians of 3 rounds of `--seconds 1`. These cores are less than half as fast as the one in the
tables above.

`plaintext`, req/s:

| target | 1 core | 4 cores | 8 cores | CPU µs/req, 1 / 4 / 8 | cores used, of 8 |
|---|---:|---:|---:|---:|---:|
| `nativekit-c` | 93,981 | 341,261 (3.6x) | 599,102 (6.4x) | 10.7 / 10.3 / 9.8 | 5.9 |
| `haxeon-aot` | 81,723 | 310,760 (3.8x) | 659,946 (8.1x) | 12.2 / 12.1 / 11.0 | 7.3 |
| `rust` | 97,291 | 384,582 (4.0x) | 500,700 (5.1x) | 10.3 / 9.8 / 10.5 | 5.3 |
| `node` | 37,561 | 143,776 (3.8x) | 255,308 (6.8x) | 26.6 / 27.9 / 28.4 | 7.3 |
| `dotnet` | 29,552 | 125,612 (4.3x) | 218,419 (7.4x) | 33.7 / 31.5 / 33.1 | 6.9 |

`json`, req/s:

| target | 1 core | 4 cores | 8 cores | CPU µs/req, 1 / 4 / 8 | cores used, of 8 |
|---|---:|---:|---:|---:|---:|
| `nativekit-c` | 88,899 | 383,339 (4.3x) | 518,458 (5.8x) | 11.3 / 10.4 / 11.4 | 6.1 |
| `haxeon-aot` | 71,680 | 304,163 (4.2x) | 591,662 (8.3x) | 13.8 / 13.2 / 12.7 | 7.5 |
| `rust` | 99,368 | 382,794 (3.9x) | 509,867 (5.1x) | 10.1 / 10.5 / 10.9 | 5.5 |
| `node` | 32,787 | 116,554 (3.6x) | 212,561 (6.5x) | 30.5 / 32.3 / 32.8 | 7.6 |
| `dotnet` | 21,424 | 85,230 (4.0x) | 127,264 (5.9x) | 46.7 / 46.3 / 49.2 | 5.9 |

- **Processes on one port scale with the cores.** A request costs a Haxeon server the same CPU time on eight cores as on one, and
  four cores answer about four times as many. Factors above the number of cores are noise.
- **Do not rank the targets by the 8-core column.** Other work was running on the machine, and `nativekit-c` and `rust` got only 5 to 6
  of the 8 cores in it. Their CPU time a request is still the lowest. A repeat was noisier still and is not shown.
- **The driver was not the limit**: its busiest thread was at most 34% busy.

**One process does not use more cores.** Given four of these cores, one `nativekit-c` process answered 79,790 `plaintext`
requests a second and one `haxeon-aot` 80,549, on 1.2 cores of CPU time: no more than on one core (2 rounds). The I/O loop and
the program's thread hand each request to each other and mostly take turns.

## What the Haxe side cost, before and after

This was measured before NativeKit's change above; the shares of C are of the slower server.

The servers built before the changes to `packages/http` below, interleaved with those after (5 rounds, `--seconds 1`):

| | before | after | change | of C, before | of C, after | CPU over C's, before | after |
|---|---:|---:|---:|---:|---:|---:|---:|
| `json`, AOT | 118,542 | 139,101 | +17% | 80% | 94% | 1.66 µs | 0.35 µs |
| `json`, JIT | 103,856 | 128,440 | +24% | 70% | 87% | 2.87 µs | 1.08 µs |
| `plaintext`, AOT | 155,572 | 156,541 | +1% | 98% | 98% | 0.26 µs | 0.13 µs |
| `plaintext`, JIT | 146,077 | 156,849 | +7% | 92% | 98% | 0.64 µs | 0.18 µs |

The 3-round run above has the same `json` gains (+18% and +23%) and more for `plaintext` (+5% and +8%). AOT's `plaintext`
gain is within what rounds differ by. `upload`, `file` and `sse_mixed` did not change measurably.

A sampling profile of `json` had 43% of the program's thread in allocation, about 5 KB a request. What changed:

1. **Headers and the client's address are decoded when asked for.** A request keeps a copy of NativeKit's header table (one
   block) instead of a string pair for each header. `headerValue` asks NativeKit's case-insensitive lookup. The copy is the
   request's own, so headers can still be read after the handler returned and the event is gone.
2. **`path` and `query` come from `target`**, not from two more copies of native bytes.
3. **Requests are kept by their `Int` handle**, not by the text of their 64-bit id, built for every event.
4. **`respondText` reuses its native response record**, one for each thread, with its `Content-Type` header. NativeKit copies a
   response before it returns.
5. **NativeKit's last error is read after failures only**; it was copied to a string on every success.
6. **An arriving request makes no closure**, and a closing one makes one only when the program registered `onClose`.
7. **A body shorter than 16 KiB is read into a buffer of its size**, not of 16 KiB. (No workload here measures it.)

Tried and left out: giving the program the buffer a body was read into, instead of a copy. AOT did not gain, and the JIT's `upload`
lost 15%.

Three faults were found on the way and fixed, each with a test in `packages/http/tests`:

- The end of an upload could be told twice (once read, once by its event), so a program answered twice and `respondText` threw.
  The package's own smoke test failed 4 times in 10 for it.
- A header that is not UTF-8 threw from `EventPump.poll`, so any client could raise an exception in the program's event loop.
  Such text is now read as Latin-1.
- A header with an empty value was missing from `headers`.

## Phase 2 scope (ADR 0020)

### NativeKit's own costs first

Handle slots, wake-ups, copies and body reads are done ([above](#nativekits-server-before-and-after)). What is left:

1. **File transfers to slow clients spin.** When `sendfile` answers `EAGAIN`, `on_file_send_step` submits it again at once
   rather than waiting for the socket to be writable. (From reading the code; not measured.)
2. **`sendfile` in 256 KiB steps**, each a trip through the thread pool. Larger steps, or a non-blocking `sendfile` on the
   loop, would close some of the distance to Python's 9.5 GiB/s.

### Several I/O loops

Done, as a process for each core on one port: `HttpServerOptions.reusePort` ([above](#several-cores)). Several I/O loops in one
process were designed and not built. They would feed the same program thread, which does 35 to 40% of a request's work in a
Haxeon server, so they could not pass 2.5 to 3 times one core. ADR 0020 has the reasons and when to look again.

### WebSocket upgrade

- An `Upgrade: websocket` request arrives like any other. The program accepts it with a new
  `nk_http_server_upgrade(request, options, &transport)`, or answers it with an ordinary response.
- On acceptance the loop writes the 101, takes the socket from the HTTP connection with the bytes read past the head, and
  gives it to `nk_transport`; the request closes with `NK_OK`. In Haxe: `request.upgrade()`, a `Result` of the transport
  type clients already use.
- It waits for the ADR's step 2, transports on the I/O loop: they have a thread for each connection today. The framing and its
  limits are `transport.cpp`'s and are not written again.
- The HTTP timers stop at the upgrade, and the transport's take over. Test a frame sent in the same packet as the handshake.

### TLS and HTTP/2

| Option | For | Against |
|---|---|---|
| A reverse proxy in front (the ADR's decision) | nothing to build or patch; certificates, HTTP/2 and HTTP/3 are its job | a second process to run |
| TLS on the loop (OpenSSL or BoringSSL over memory buffers) | one process; needed for HTTP/2 to browsers | a security-critical dependency to ship and update; files lose `sendfile` unless the kernel does TLS |
| HTTP/2 (nghttp2, after TLS) | many streams on a connection | the request, backpressure and limit code assumes one request for each connection |

Keep the proxy for Phase 2. If a program must serve TLS itself, add TLS alone, off by default, and leave HTTP/2 until something
measures a need for it.
