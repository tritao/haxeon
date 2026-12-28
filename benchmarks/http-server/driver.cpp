// The benchmark's HTTP/1.1 load driver: epoll threads, blocking on nothing but the server.
//
//   driver [--threads N] load PORT PID[,PID...] SECONDS WARMUP CONNECTIONS SSE TARGET EXPECTED_BODY [HEADER...]
//   driver upload PORT PID BYTES ROUNDS
//   driver file PORT PID FILE ROUNDS
//
// Each of the N threads (one unless told otherwise) has its own epoll and an equal share of the connections. A server
// may be several processes on one port: its numbers are their sums.
//
// It reads the server's resident set and CPU time from /proc/PID itself, so the numbers are taken while the connections
// are open and over exactly the measured window. It prints one JSON object, and exits with 1 at the first wrong answer.
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <sys/epoll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <barrier>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

[[noreturn]] void fail(const std::string &message) {
    std::fprintf(stderr, "driver: %s\n", message.c_str());
    std::exit(1);
}

uint64_t now_ns() {
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                     std::chrono::steady_clock::now().time_since_epoch())
                                     .count());
}

// --- The server's process -------------------------------------------------------------------------------------------

struct Server {
    int port;
    std::vector<int> pids;

    // The sum over the server's processes.
    uint64_t status_kib(const char *field) const {
        uint64_t sum = 0;
        for (const int pid : pids)
            sum += status_kib(pid, field);
        return sum;
    }
    uint64_t rss_kib() const { return status_kib("VmRSS"); }
    uint64_t peak_kib() const { return status_kib("VmHWM"); }
    void reset_peak() const {
        for (const int pid : pids) {
            std::ofstream file("/proc/" + std::to_string(pid) + "/clear_refs");
            if (!(file << "5" << std::flush))
                fail("cannot reset the server's peak resident set");
        }
    }
    // User and system time of every thread of every process, in seconds.
    double cpu_seconds() const {
        unsigned long ticks = 0;
        for (const int pid : pids) {
            std::ifstream file("/proc/" + std::to_string(pid) + "/stat");
            std::string line;
            std::getline(file, line);
            const size_t name_end = line.rfind(')');
            if (name_end == std::string::npos)
                fail("the server is gone");
            unsigned long user = 0, system = 0;
            std::sscanf(line.c_str() + name_end + 2, "%*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu", &user,
                        &system);
            ticks += user + system;
        }
        return static_cast<double>(ticks) / static_cast<double>(sysconf(_SC_CLK_TCK));
    }

  private:
    static uint64_t status_kib(int pid, const char *field) {
        std::ifstream file("/proc/" + std::to_string(pid) + "/status");
        const size_t length = std::strlen(field);
        for (std::string line; std::getline(file, line);)
            if (line.compare(0, length, field) == 0)
                return std::strtoull(line.c_str() + length + 1, nullptr, 10);
        fail("the server is gone");
    }
};

double cpu_seconds_of_this_thread() {
    timespec time{};
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time);
    return static_cast<double>(time.tv_sec) + static_cast<double>(time.tv_nsec) / 1e9;
}

// --- Sockets and responses ------------------------------------------------------------------------------------------

int connect_to(int port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_port = htons(static_cast<uint16_t>(port));
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (fd < 0 || connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0)
        fail(std::string("connect: ") + std::strerror(errno));
    const int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    const timeval limit{20, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit));
    return fd;
}

void send_all(int fd, const char *data, size_t size) {
    while (size > 0) {
        const ssize_t sent = send(fd, data, size, MSG_NOSIGNAL);
        if (sent <= 0)
            fail(std::string("send: ") + std::strerror(errno));
        data += sent;
        size -= static_cast<size_t>(sent);
    }
}

// The status and the declared body length of a complete head, which ends before `head_size`.
struct Head {
    int status = 0;
    int64_t length = -1;
    size_t size = 0;
};

bool parse_head(std::string_view text, Head &head) {
    const size_t end = text.find("\r\n\r\n");
    if (end == std::string_view::npos)
        return false;
    head.size = end + 4;
    if (text.size() < 12 || text.substr(0, 9) != "HTTP/1.1 ")
        fail("not an HTTP/1.1 answer: " + std::string(text.substr(0, 40)));
    head.status = std::atoi(text.data() + 9);
    constexpr std::string_view name = "content-length:";
    for (size_t at = text.find("\r\n") + 2; at < end; at = text.find("\r\n", at) + 2) {
        if (strncasecmp(text.data() + at, name.data(), name.size()) == 0) {
            head.length = std::strtoll(text.data() + at + name.size(), nullptr, 10);
            break;
        }
    }
    return true;
}

double percentile_us(const std::vector<uint32_t> &sorted, double percent) {
    if (sorted.empty())
        return 0;
    return sorted[static_cast<size_t>(percent / 100.0 * static_cast<double>(sorted.size() - 1))] / 1000.0;
}

// --- load: keep-alive connections with one request each in flight, beside idle SSE watchers -------------------------

struct Connection {
    int fd = -1;
    uint64_t sent_at = 0;
    std::string received;
};

struct Load {
    int port;
    std::string request;
    std::string expected;
    double seconds;
    double warmup;
};

// What one thread measured, from when it began measuring until it stopped.
struct ThreadResult {
    std::vector<uint32_t> latencies;
    double cpu = 0;
};

// One thread's connections. Every thread connects before any sends; they measure over the same window, whose ends
// `at_start` and `at_end` are called at, by the first thread alone.
template <typename AtStart, typename AtEnd>
void run_thread(const Load &load, size_t count, std::barrier<> &connected, const std::atomic<uint64_t> &started,
                ThreadResult &result, bool first, AtStart at_start, AtEnd at_end) {
    const int epoll = epoll_create1(0);
    std::vector<Connection> connections(count);
    for (size_t i = 0; i < connections.size(); ++i) {
        auto &connection = connections[i];
        connection.fd = connect_to(load.port);
        fcntl(connection.fd, F_SETFL, O_NONBLOCK);
        epoll_event event{};
        event.events = EPOLLIN;
        event.data.u64 = i;
        epoll_ctl(epoll, EPOLL_CTL_ADD, connection.fd, &event);
    }

    // Requests are far smaller than a socket's buffer, so one send always takes a whole one.
    const auto send_request = [&](Connection &connection) {
        connection.sent_at = now_ns();
        if (send(connection.fd, load.request.data(), load.request.size(), MSG_NOSIGNAL) !=
            static_cast<ssize_t>(load.request.size()))
            fail("a request was not taken whole");
    };
    result.latencies.reserve(4'000'000);
    connected.arrive_and_wait(); // The main thread sets `started` once all have arrived here,
    connected.arrive_and_wait(); // and this lets them go.
    const uint64_t measure_at = started + static_cast<uint64_t>(load.warmup * 1e9);
    const uint64_t stop_at = measure_at + static_cast<uint64_t>(load.seconds * 1e9);
    bool measuring = false;
    double cpu_from = 0;
    for (auto &connection : connections)
        send_request(connection);
    epoll_event ready[256];
    char buffer[16384];
    for (uint64_t now = now_ns(); now < stop_at; now = now_ns()) {
        if (!measuring && now >= measure_at) {
            measuring = true;
            cpu_from = cpu_seconds_of_this_thread();
            if (first)
                at_start();
        }
        const int events = epoll_wait(epoll, ready, 256, 5000);
        if (events == 0)
            fail("no answer for 5 seconds");
        for (int i = 0; i < events; ++i) {
            auto &connection = connections[ready[i].data.u64];
            const ssize_t size = recv(connection.fd, buffer, sizeof(buffer), 0);
            if (size <= 0) {
                if (size < 0 && errno == EAGAIN)
                    continue;
                fail("the server closed a keep-alive connection");
            }
            std::string_view text(buffer, static_cast<size_t>(size));
            if (!connection.received.empty()) {
                connection.received.append(text);
                text = connection.received;
            }
            Head head;
            const bool whole = parse_head(text, head) && head.length >= 0 &&
                               text.size() >= head.size + static_cast<size_t>(head.length);
            if (!whole) {
                if (connection.received.empty())
                    connection.received = text;
                continue;
            }
            if (head.status != 200 || text.substr(head.size) != load.expected)
                fail("wrong answer: " + std::string(text));
            const uint64_t answered = now_ns();
            if (answered >= measure_at && answered <= stop_at)
                result.latencies.push_back(static_cast<uint32_t>(answered - connection.sent_at));
            connection.received.clear();
            send_request(connection);
        }
    }
    if (first)
        at_end();
    result.cpu = cpu_seconds_of_this_thread() - cpu_from;
    // The connections stay open: the server's memory is read after this, and other threads may still measure.
}

int run_load(const Server &server, size_t threads, int argc, char **argv) {
    if (argc < 6)
        fail("load needs SECONDS WARMUP CONNECTIONS SSE TARGET EXPECTED_BODY");
    Load load{server.port, std::string("GET ") + argv[4] + " HTTP/1.1\r\nHost: 127.0.0.1\r\n", argv[5],
              std::atof(argv[0]), std::atof(argv[1])};
    const auto count = static_cast<size_t>(std::atoi(argv[2]));
    const int watchers = std::atoi(argv[3]);
    for (int i = 6; i < argc; ++i)
        load.request += std::string(argv[i]) + "\r\n";
    load.request += "\r\n";
    if (count < threads)
        fail("a thread would have no connection");

    const uint64_t rss_before = server.rss_kib();
    std::vector<int> events_fds;
    for (int i = 0; i < watchers; ++i) {
        const int fd = connect_to(server.port);
        constexpr std::string_view subscribe = "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        send_all(fd, subscribe.data(), subscribe.size());
        events_fds.push_back(fd);
    }
    for (const int fd : events_fds) {
        std::string text;
        char buffer[1024];
        while (text.find("data: ready\n\n") == std::string::npos) {
            const ssize_t size = recv(fd, buffer, sizeof(buffer), 0);
            if (size <= 0)
                fail("an SSE watcher got no event");
            text.append(buffer, static_cast<size_t>(size));
        }
    }
    const uint64_t rss_watchers = server.rss_kib();

    std::barrier<> connected(static_cast<std::ptrdiff_t>(threads + 1));
    std::atomic<uint64_t> started{0};
    std::vector<ThreadResult> results(threads);
    double cpu_from = 0, cpu = 0, elapsed = 0;
    uint64_t rss_live = 0, measured_from = 0;
    std::vector<std::thread> running;
    for (size_t i = 0; i < threads; ++i)
        running.emplace_back([&, i] {
            run_thread(
                load, count / threads + (i < count % threads ? 1 : 0), connected, started, results[i], i == 0,
                [&] {
                    measured_from = now_ns();
                    cpu_from = server.cpu_seconds();
                },
                [&] {
                    cpu = server.cpu_seconds() - cpu_from;
                    elapsed = static_cast<double>(now_ns() - measured_from) / 1e9;
                    rss_live = server.rss_kib();
                });
        });
    connected.arrive_and_wait();
    started = now_ns();
    connected.arrive_and_wait();
    for (auto &thread : running)
        thread.join();

    std::vector<uint32_t> latencies;
    double driver_cpu = 0, busiest = 0;
    for (const auto &result : results) {
        latencies.insert(latencies.end(), result.latencies.begin(), result.latencies.end());
        driver_cpu += result.cpu;
        busiest = std::max(busiest, result.cpu / load.seconds);
    }
    std::sort(latencies.begin(), latencies.end());
    if (latencies.empty())
        fail("no request was measured");
    const auto requests = static_cast<double>(latencies.size());
    std::printf("{\"requests\": %zu, \"rps\": %.1f, \"p50_us\": %.1f, \"p95_us\": %.1f, \"p99_us\": %.1f, "
                "\"cpu_us_per_request\": %.3f, \"cpu_cores\": %.2f, \"driver_cores\": %.2f, "
                "\"busiest_driver_thread\": %.2f, \"rss_before_kib\": %llu, \"rss_watchers_kib\": %llu, "
                "\"rss_live_kib\": %llu}\n",
                latencies.size(), requests / load.seconds, percentile_us(latencies, 50), percentile_us(latencies, 95),
                percentile_us(latencies, 99), cpu * 1e6 / (requests * elapsed / load.seconds), cpu / elapsed,
                driver_cpu / load.seconds, busiest, static_cast<unsigned long long>(rss_before),
                static_cast<unsigned long long>(rss_watchers), static_cast<unsigned long long>(rss_live));
    return 0;
}

// --- upload and file: one connection moving a large body, round after round ------------------------------------------

std::string read_answer(int fd, Head &head) {
    std::string text;
    char buffer[4096];
    while (!parse_head(text, head) || text.size() < head.size + static_cast<size_t>(std::max<int64_t>(head.length, 0))) {
        const ssize_t size = recv(fd, buffer, sizeof(buffer), 0);
        if (size <= 0)
            fail("the server closed before its answer was whole");
        text.append(buffer, static_cast<size_t>(size));
    }
    return text.substr(head.size);
}

int run_upload(const Server &server, int argc, char **argv) {
    if (argc != 2)
        fail("upload needs BYTES ROUNDS");
    const size_t size = std::strtoull(argv[0], nullptr, 10);
    const int rounds = std::atoi(argv[1]);
    std::string body(size, '\0');
    uint32_t sum = 0;
    for (size_t i = 0; i < size; ++i) {
        const auto byte = static_cast<uint8_t>(i * 31 + (i >> 12));
        body[i] = static_cast<char>(byte);
        sum = (sum + byte) & 0x7fffffffu;
    }
    const std::string expected = std::to_string(size) + ":" + std::to_string(sum);
    const std::string head_text = "POST /upload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/octet-stream\r\n"
                                  "Content-Length: " + std::to_string(size) + "\r\n\r\n";
    const int fd = connect_to(server.port);
    const uint64_t rss_before = server.rss_kib();
    server.reset_peak();
    std::vector<double> rates;
    for (int round = 0; round <= rounds; ++round) { // The first is a warm-up.
        const uint64_t from = now_ns();
        send_all(fd, head_text.data(), head_text.size());
        send_all(fd, body.data(), body.size());
        Head head;
        const std::string answer = read_answer(fd, head);
        if (head.status != 200 || answer != expected)
            fail("wrong checksum: " + answer + ", expected " + expected);
        if (round > 0)
            rates.push_back(static_cast<double>(size) / 1048576.0 / (static_cast<double>(now_ns() - from) / 1e9));
    }
    std::sort(rates.begin(), rates.end());
    std::printf("{\"mib_per_second\": %.1f, \"rss_before_kib\": %llu, \"peak_kib\": %llu}\n", rates[rates.size() / 2],
                static_cast<unsigned long long>(rss_before), static_cast<unsigned long long>(server.peak_kib()));
    return 0;
}

int run_file(const Server &server, int argc, char **argv) {
    if (argc != 2)
        fail("file needs FILE ROUNDS");
    std::ifstream input(argv[0], std::ios::binary);
    const std::string content((std::istreambuf_iterator<char>(input)), {});
    const int rounds = std::atoi(argv[1]);
    if (content.empty())
        fail("the file is empty or missing");
    const int fd = connect_to(server.port);
    std::vector<char> buffer(1 << 20);
    // One answer's MiB/s. Its bytes are compared with the file's only when `verify`, outside the measured rounds.
    const auto fetch = [&](size_t from, size_t to, bool ranged, bool verify) {
        std::string request = "GET /file HTTP/1.1\r\nHost: 127.0.0.1\r\n";
        if (ranged)
            request += "Range: bytes=" + std::to_string(from) + "-" + std::to_string(to - 1) + "\r\n";
        request += "\r\n";
        const uint64_t started = now_ns();
        send_all(fd, request.data(), request.size());
        std::string text;
        Head head;
        while (!parse_head(text, head)) {
            const ssize_t size = recv(fd, buffer.data(), 4096, 0);
            if (size <= 0)
                fail("the server closed before its answer's head");
            text.append(buffer.data(), static_cast<size_t>(size));
        }
        if (head.status != (ranged ? 206 : 200) || head.length != static_cast<int64_t>(to - from))
            fail("wrong file answer: " + text.substr(0, head.size));
        size_t at = from + (text.size() - head.size);
        if (verify && content.compare(from, at - from, text, head.size) != 0)
            fail("wrong file bytes");
        while (at < to) {
            const ssize_t size = recv(fd, buffer.data(), std::min(buffer.size(), to - at), 0);
            if (size <= 0)
                fail("the server closed inside the file");
            if (verify && std::memcmp(buffer.data(), content.data() + at, static_cast<size_t>(size)) != 0)
                fail("wrong file bytes");
            at += static_cast<size_t>(size);
        }
        return static_cast<double>(to - from) / 1048576.0 / (static_cast<double>(now_ns() - started) / 1e9);
    };
    const uint64_t rss_before = server.rss_kib();
    server.reset_peak();
    const size_t half = content.size() / 2, quarter = content.size() / 4;
    std::vector<double> full, range;
    for (int round = 0; round <= rounds; ++round) {
        const double whole = fetch(0, content.size(), false, round == 0);
        const double part = fetch(quarter, quarter + half, true, round == 0);
        if (round > 0) {
            full.push_back(whole);
            range.push_back(part);
        }
    }
    std::sort(full.begin(), full.end());
    std::sort(range.begin(), range.end());
    std::printf("{\"full_mib_per_second\": %.1f, \"range_mib_per_second\": %.1f, \"rss_before_kib\": %llu, "
                "\"peak_kib\": %llu}\n",
                full[full.size() / 2], range[range.size() / 2], static_cast<unsigned long long>(rss_before),
                static_cast<unsigned long long>(server.peak_kib()));
    return 0;
}

} // namespace

int main(int argc, char **argv) {
    int threads = 1;
    if (argc > 2 && std::string_view(argv[1]) == "--threads") {
        threads = std::atoi(argv[2]);
        argc -= 2;
        argv += 2;
    }
    if (argc < 4 || threads < 1) {
        std::fprintf(stderr, "usage: driver [--threads N] load|upload|file PORT PID[,PID...] ...\n");
        return 2;
    }
    rlimit files{};
    getrlimit(RLIMIT_NOFILE, &files);
    files.rlim_cur = files.rlim_max;
    setrlimit(RLIMIT_NOFILE, &files);
    Server server{std::atoi(argv[2]), {}};
    for (const char *at = argv[3]; at; at = std::strchr(at, ','))
        server.pids.push_back(std::atoi(*at == ',' ? ++at : at));
    const std::string_view mode = argv[1];
    if (mode == "load")
        return run_load(server, static_cast<size_t>(threads), argc - 4, argv + 4);
    if (threads != 1)
        fail("only load has threads");
    if (mode == "upload")
        return run_upload(server, argc - 4, argv + 4);
    if (mode == "file")
        return run_file(server, argc - 4, argv + 4);
    fail("unknown mode");
}
