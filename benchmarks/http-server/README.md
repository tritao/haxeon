# HTTP server benchmark

How fast `haxeon-http`'s `HttpServer` answers, against NativeKit's C API (what Haxe adds to it) and against the HTTP servers
of other runtimes. NativeKit's server is libuv and llhttp behind an event queue
([its ADR 0020](../../vendor/nativekit/docs/decisions/0020-native-io-loop-and-http-server.md)).

```sh
python3 benchmarks/http-server/run.py                                         # everything, about 5 minutes
python3 benchmarks/http-server/run.py --targets nativekit-c,haxeon-aot --workloads plaintext,json --rounds 5
python3 benchmarks/http-server/run.py --compare before=/tmp/kept/http-server-bench    # beside a server built earlier
```

It needs Linux, `taskset`, a C++20 compiler and, for Haxeon's targets, `scripts/build-native.sh` done. A target whose tools are
missing is skipped with the reason. Everything it builds goes to `build/`. The Rust server downloads hyper, at the versions
`Cargo.lock` pins, the first time.

## Method

- **One core each.** `taskset` pins the server, all its threads included, to one fast core, and the driver to another.
  NativeKit's server has two threads, the I/O loop and the program's; here they share that core.
- **`driver.cpp`** is one epoll thread. Each connection has one request in flight. It compares every answer's status and body
  with what it expects and fails the round on the first wrong one; a file's bytes are compared once, outside the timing.
- **Fresh server for each workload and round.** Rounds are the outer loop, so a change in the machine's load falls on every
  target alike. Tables show medians, and `min-max` of the rates.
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
| `nativekit-c` | C++ on `nk_http_server` |
| `haxeon-aot` | `HttpServer`, `haxeon build --build-mode=release` |
| `haxeon-jit` | the same program's release bytecode on the HashLink JIT |
| `node` | Node 22 `node:http`: libuv and llhttp too |
| `rust` | hyper 1 on tokio's current-thread runtime |
| `dotnet` | Kestrel, ASP.NET Core 9 minimal API |
| `dart-aot`, `dart-jit` | `dart:io` `HttpServer`, Dart 3.13 |
| `python` | Python 3.12 `http.server`, a thread for each connection |

## Results

2026-12-28, Intel Core i5-13600K (server on CPU 2, driver on CPU 4, both performance cores), Linux 6.8, `--seconds 1 --warmup 0.6`,
3 rounds. Other work was running on the machine: some rounds of `node`, `rust` and the JIT lost most of their rate to it (the
low minimums), and their medians are of the other two.

### `plaintext`: 256 keep-alive connections

| target | req/s | min-max | of C | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `nativekit-c` | 160,863 | 159,851-163,926 | 100% | 1.59 | 1.61 | 1.87 | 6.19 | 13.4 |
| `haxeon-aot` | 159,624 | 157,935-161,194 | 99% | 1.60 | 1.69 | 2.09 | 6.27 | 81.5 |
| `haxeon-jit` | 158,576 | 157,821-158,822 | 99% | 1.60 | 1.66 | 2.46 | 6.24 | 82.6 |
| `node` | 137,953 | 31,273-139,418 | 86% | 1.80 | 2.01 | 2.43 | 7.25 | 96.9 |
| `rust` | 290,558 | 51,033-294,144 | 181% | 0.87 | 1.08 | 1.12 | 3.41 | 5.0 |
| `dotnet` | 140,158 | 138,473-143,740 | 87% | 1.80 | 2.75 | 4.32 | 6.96 | 71.1 |
| `dart-aot` | 64,433 | 57,704-66,434 | 40% | 3.99 | 4.39 | 5.22 | 15.52 | 16.4 |
| `dart-jit` | 62,604 | 62,444-65,057 | 39% | 4.02 | 5.82 | 7.99 | 15.70 | 77.3 |
| `python` | 39,236 | 37,999-39,938 | 24% | 4.47 | 5.36 | 6.68 | 25.49 | 26.8 |

### `json`: 256 keep-alive connections

| target | req/s | min-max | of C | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `nativekit-c` | 147,026 | 140,047-148,896 | 100% | 1.71 | 1.90 | 3.42 | 6.74 | 13.6 |
| `haxeon-aot` | 138,828 | 138,184-140,159 | 94% | 1.80 | 1.96 | 3.10 | 7.13 | 82.4 |
| `haxeon-jit` | 127,182 | 38,705-128,293 | 87% | 1.97 | 2.20 | 3.01 | 7.86 | 83.6 |
| `node` | 112,504 | 24,042-124,493 | 77% | 2.23 | 2.43 | 2.83 | 8.89 | 81.2 |
| `rust` | 272,302 | 39,676-277,057 | 185% | 0.93 | 0.97 | 1.07 | 3.67 | 5.2 |
| `dotnet` | 110,756 | 109,510-117,257 | 75% | 2.19 | 3.83 | 5.61 | 8.94 | 79.1 |
| `dart-aot` | 54,268 | 53,589-55,842 | 37% | 4.70 | 5.20 | 7.24 | 18.43 | 18.9 |
| `dart-jit` | 54,843 | 42,830-55,022 | 37% | 4.51 | 5.42 | 8.89 | 18.23 | 77.2 |
| `python` | 25,637 | 25,266-26,130 | 17% | 5.99 | 7.72 | 9.63 | 39.19 | 27.5 |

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
| `nativekit-c` | 149,016 | 148,104-150,054 | 100% | 1.64 | 1.77 | 3.89 | 6.62 | 15.0 | 3.5 |
| `haxeon-aot` | 148,662 | 147,814-150,761 | 100% | 1.66 | 1.72 | 2.23 | 6.66 | 83.2 | 4.5 |
| `haxeon-jit` | 140,415 | 30,407-144,611 | 94% | 1.71 | 1.87 | 4.53 | 7.05 | 84.4 | 4.5 |
| `node` | 136,113 | 16,958-138,005 | 91% | 1.78 | 2.04 | 2.39 | 7.35 | 99.2 | 26.3 |
| `rust` | 291,427 | 281,149-292,998 | 196% | 0.85 | 0.87 | 0.90 | 3.43 | 10.6 | 11.5 |
| `dotnet` | 136,897 | 130,802-140,025 | 92% | 1.80 | 2.67 | 4.68 | 7.14 | 77.5 | 36.8 |
| `dart-aot` | 64,652 | 63,426-64,732 | 43% | 3.90 | 4.18 | 4.47 | 15.47 | 43.6 | 23.0 |
| `dart-jit` | 66,620 | 59,507-67,008 | 45% | 3.79 | 4.15 | 4.99 | 15.01 | 98.9 | 33.4 |
| `python` | 40,741 | 40,387-40,884 | 27% | 4.74 | 5.41 | 6.10 | 24.55 | 43.1 | 33.0 |

What stands out:

- **Haxe costs little over C**: 1% of the rate for `plaintext`, 6% (AOT) and 13% (JIT) for `json`.
- **Haxeon is ahead of Node**, on the same libuv and llhttp, in every small-request workload, and behind hyper, which answers on the
  thread that reads the socket: NativeKit's server is itself at 55% of hyper. See [Phase 2](#phase-2-scope-adr-0020).
- **Memory.** An idle SSE connection costs 4.5 KiB, against 11.5 (hyper) to 37 (Kestrel). The 65 MiB more than C's that Haxeon
  has after load is garbage: the collector does not run before 64 MiB of allocation. A program that would rather collect
  sooner calls `std.memory.Collector.setMinimumTriggerBytes`.
- **Upload** measures the program's loop over the bytes as much as the server. Files never pass through the program, so all
  three NativeKit servers are alike.
- **Python's file rate** is one `sendfile` for the whole file on the connection's own thread. NativeKit goes through libuv's
  thread pool every 256 KiB.

With a second core for the server (`--server-cpus 2,6`, 5 rounds), the I/O loop and the program run at once:

| target | `plaintext` req/s | p99 ms | `json` req/s | p99 ms |
|---|---:|---:|---:|---:|
| `nativekit-c` | 193,099 | 1.38 | 181,933 | 1.51 |
| `haxeon-aot` | 198,740 | 1.33 | 191,206 | 1.68 |
| `haxeon-jit` | 201,798 | 1.39 | 197,794 | 1.67 |

That is only 1.2 to 1.5 times one core. The Haxe servers are no slower than C here: the I/O loop sets the rate. A program that is
a little slower probably finds more events at each wake-up, and so wakes less often.

## What the Haxe side cost, before and after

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

Nothing here is changed yet; `vendor/nativekit` is as it was. In order of what they matter:

1. **Handle slots are used up.** `HandleRegistry` retires a slot after 4,095 uses, and `insert` looks for a free slot from the
   first, past every retired one, under the registry's lock. A server gets slower as it runs: after 5.6 million requests
   `nativekit-c` answered 129,000 a second beside 161,000 for a fresh one on the same core. At 2^20 slots, about 4.3 billion
   requests, no handle is left and every request gets a 503. It needs a free list, and wider generations or handles for
   requests that are not the registry's.
2. **File transfers to slow clients spin.** When `sendfile` answers `EAGAIN`, `on_file_send_step` submits it again at once
   rather than waiting for the socket to be writable. (From reading the code; not measured.)
3. **A wake-up for every event and every answer.** `push_event` wakes GLib's main context and `respond` calls `uv_async_send`
   whether or not the other side sleeps. A flag that says so would save the system calls under load.
4. **Copies and allocations for each request.** The event's payload is packed into a vector and copied again by
   `EventQueue::poll`, which could hand it over. The bridge, its resource and the posted closure are an allocation or more each.
5. **`sendfile` in 256 KiB steps**, each a trip through the thread pool. Larger steps, or a non-blocking `sendfile` on the
   loop, would close some of the distance to Python's 9.5 GiB/s.
6. **`nk_http_server_body_read` erases what it read from the front of a chunk**, moving the rest. An offset would do.

### Several I/O loops

One I/O loop carries every connection, and the two-core run shows it is what limits a server.

- `nk_http_server_options` gains `io_loops` (0 and 1 mean today's). Each loop is a thread with its own `uv_loop_t`, listener and
  connections, which never move. A request's bridge names its loop, and `respond` posts there. `nk::io::IoLoop` is one
  instance today and becomes a set; transports keep the first.
- On Linux every listener binds with libuv's `UV_TCP_REUSEPORT`, and the kernel spreads connections. Where libuv does not
  support the flag (macOS, Windows), one loop accepts and hands sockets out in turn.
- `max_connections` and the counters become the server's atomics, checked at accept. Port 0 is bound by the first listener,
  and the others take the port it got. Destroying the server waits for every loop.
- The program still answers on one thread, through one queue. That keeps the event model, and serves programs whose handlers
  are short; beyond it the limit is the program's thread, and the way on is several processes on one port.
- Measure with this benchmark: `--server-cpus` with 2, 3 and 5 cores, and a driver with as many threads.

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
