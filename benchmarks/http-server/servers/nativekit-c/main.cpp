// The benchmark's server over nk_http_server directly: what the Haxe servers cost beyond this is Haxe and HXI dispatch.
#include "nativekit.h"
#include "nativekit_http_server.h"
#include "nativekit_time.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <string_view>
#include <unordered_map>

namespace {

struct Upload {
    uint64_t size = 0;
    uint32_t sum = 0;
};

std::string file_path;
std::unordered_map<nk_http_server_request, Upload> uploads;

[[noreturn]] void die(const char *what) {
    std::fprintf(stderr, "%s: %s\n", what, nk_last_error());
    std::exit(1);
}

void check(nk_result result, const char *what) {
    if (result != NK_OK)
        die(what);
}

void respond(nk_http_server_request request, uint32_t status, std::string_view body,
             std::string_view content_type = "text/plain; charset=utf-8") {
    nk_http_header header{};
    header.name = "Content-Type";
    header.name_size = 12;
    header.value = content_type.data();
    header.value_size = static_cast<uint32_t>(content_type.size());
    nk_http_server_response response{};
    response.struct_size = sizeof(response);
    response.status_code = status;
    response.headers = &header;
    response.header_count = 1;
    response.body = body.data();
    response.body_size = body.size();
    check(nk_http_server_respond(request, &response), "respond");
}

void append_json(std::string &out, std::string_view text) {
    out += '"';
    for (const char c : text) {
        if (c == '"' || c == '\\') {
            out += '\\';
            out += c;
        } else if (static_cast<unsigned char>(c) < 0x20) {
            char escaped[8];
            std::snprintf(escaped, sizeof(escaped), "\\u%04x", c);
            out += escaped;
        } else {
            out += c;
        }
    }
    out += '"';
}

int hex(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

std::string query_value(std::string_view query, std::string_view name) {
    while (!query.empty()) {
        const auto end = query.find('&');
        const auto pair = query.substr(0, end);
        const auto equals = pair.find('=');
        if (equals != std::string_view::npos && pair.substr(0, equals) == name) {
            const auto raw = pair.substr(equals + 1);
            std::string value;
            for (size_t i = 0; i < raw.size(); ++i) {
                if (raw[i] == '%' && i + 2 < raw.size() && hex(raw[i + 1]) >= 0 && hex(raw[i + 2]) >= 0) {
                    value += static_cast<char>(hex(raw[i + 1]) * 16 + hex(raw[i + 2]));
                    i += 2;
                } else {
                    value += raw[i];
                }
            }
            return value;
        }
        if (end == std::string_view::npos)
            break;
        query.remove_prefix(end + 1);
    }
    return {};
}

void drain_upload(nk_http_server_request request) {
    const auto found = uploads.find(request);
    if (found == uploads.end())
        return;
    static uint8_t buffer[16384];
    for (;;) {
        uint64_t count = 0;
        const auto status = nk_http_server_body_read(request, buffer, sizeof(buffer), &count);
        if (status != NK_OK)
            return;
        if (count == 0) {
            char text[64];
            const int size = std::snprintf(text, sizeof(text), "%llu:%u",
                                           static_cast<unsigned long long>(found->second.size), found->second.sum);
            uploads.erase(found);
            respond(request, 200, {text, static_cast<size_t>(size)});
            return;
        }
        found->second.size += count;
        for (uint64_t i = 0; i < count; ++i)
            found->second.sum = (found->second.sum + buffer[i]) & 0x7fffffffu;
    }
}

void handle(const nk_event &event) {
    nk_http_server_request_info info{};
    info.struct_size = sizeof(info);
    check(nk_http_server_event_request(&event, &info), "event_request");
    const std::string_view path(info.path, info.path_size);
    if (path == "/plaintext") {
        respond(info.request, 200, "Hello, World!");
    } else if (path == "/json") {
        nk_http_header id{};
        std::string body = "{\"message\":\"Hello, World!\",\"name\":";
        append_json(body, query_value({info.query, info.query_size}, "name"));
        body += ",\"id\":";
        append_json(body, nk_http_server_request_find_header(&info, "X-Request-Id", &id) == NK_OK
                              ? std::string_view(id.value, id.value_size)
                              : std::string_view());
        body += "}";
        respond(info.request, 200, body, "application/json");
    } else if (path == "/upload") {
        uploads.emplace(info.request, Upload{});
        drain_upload(info.request);
    } else if (path == "/file") {
        nk_http_server_file_options options{};
        options.struct_size = sizeof(options);
        options.flags = NK_HTTP_SERVER_FILE_HONOR_RANGE;
        options.file_path = file_path.c_str();
        options.length = NK_HTTP_CONTENT_LENGTH_UNKNOWN;
        check(nk_http_server_respond_file(info.request, &options), "respond_file");
    } else if (path == "/events") {
        nk_http_server_stream_options options{};
        options.struct_size = sizeof(options);
        options.status_code = 200;
        options.flags = NK_HTTP_SERVER_STREAM_SSE;
        options.content_length = NK_HTTP_CONTENT_LENGTH_UNKNOWN;
        check(nk_http_server_stream_begin(info.request, &options), "stream_begin");
        check(nk_http_server_sse_send(info.request, nullptr, nullptr, "ready"), "sse_send");
    } else {
        respond(info.request, 404, "not found");
    }
}

} // namespace

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        std::fprintf(stderr, "usage: %s FILE [PORT]\n", argv[0]);
        return 2;
    }
    file_path = argv[1];
    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    check(nk_init(&init), "nk_init");
    nk_http_server_options options{};
    options.struct_size = sizeof(options);
    options.max_body_bytes = 1ull << 30;
    // One of several processes on a port, which the first was given 0 for.
    if (argc == 3) {
        options.flags = NK_HTTP_SERVER_REUSE_PORT;
        options.port = static_cast<uint16_t>(std::atoi(argv[2]));
    }
    nk_http_server server = NK_INVALID_HANDLE;
    check(nk_http_server_create(&options, &server), "server_create");
    nk_http_server_info info{};
    info.struct_size = sizeof(info);
    check(nk_http_server_info_get(server, &info), "info_get");
    std::printf("PORT %u\n", info.bound_port);
    std::fflush(stdout);

    nk_event event{};
    event.struct_size = sizeof(event);
    for (;;) {
        check(nk_wait_events(), "wait_events");
        for (;;) {
            check(nk_poll_event(&event), "poll_event");
            if (event.kind == NK_EVENT_NONE)
                break;
            if (event.kind == NK_EVENT_HTTP_SERVER_REQUEST)
                handle(event);
            else if (event.kind == NK_EVENT_HTTP_SERVER_BODY_DATA)
                drain_upload(event.source);
            else if (event.kind == NK_EVENT_HTTP_SERVER_REQUEST_CLOSED)
                uploads.erase(event.source);
            nk_event_release(&event);
        }
    }
}
