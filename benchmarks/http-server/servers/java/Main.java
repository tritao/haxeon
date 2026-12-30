// The benchmark's server on the JDK's com.sun.net.httpserver, a virtual thread for each request.
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.InetSocketAddress;
import java.net.URLDecoder;
import java.nio.channels.Channels;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.Executors;

public class Main {
    static final String PLAIN = "text/plain; charset=utf-8";

    public static void main(String[] arguments) throws IOException {
        var path = arguments[0];
        // The server reads these as it loads. Its default keeps only 200 idle keep-alive connections and leaves Nagle on.
        System.setProperty("sun.net.httpserver.maxIdleConnections", "10000");
        System.setProperty("sun.net.httpserver.nodelay", "true");
        var server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 1024);
        server.setExecutor(Executors.newVirtualThreadPerTaskExecutor());
        server.createContext("/", exchange -> handle(exchange, path));
        server.start();
        System.out.println("PORT " + server.getAddress().getPort());
    }

    static void handle(HttpExchange exchange, String path) throws IOException {
        switch (exchange.getRequestURI().getPath()) {
            case "/plaintext" -> text(exchange, 200, "Hello, World!", PLAIN);
            case "/json" -> {
                var id = exchange.getRequestHeaders().getFirst("X-Request-Id");
                // The JDK has no JSON.
                var body = "{\"message\":\"Hello, World!\",\"name\":" + quote(query(exchange, "name")) + ",\"id\":"
                        + quote(id == null ? "" : id) + "}";
                text(exchange, 200, body, "application/json");
            }
            case "/upload" -> upload(exchange);
            case "/file" -> file(exchange, path);
            case "/events" -> events(exchange);
            default -> text(exchange, 404, "not found", PLAIN);
        }
    }

    static void text(HttpExchange exchange, int status, String body, String type) throws IOException {
        var bytes = body.getBytes(StandardCharsets.UTF_8);
        exchange.getResponseHeaders().set("Content-Type", type);
        exchange.sendResponseHeaders(status, bytes.length);
        try (var output = exchange.getResponseBody()) {
            output.write(bytes);
        }
    }

    static String query(HttpExchange exchange, String name) {
        var query = exchange.getRequestURI().getRawQuery();
        if (query == null) return "";
        for (var pair : query.split("&")) {
            var equals = pair.indexOf('=');
            var key = equals < 0 ? pair : pair.substring(0, equals);
            if (URLDecoder.decode(key, StandardCharsets.UTF_8).equals(name))
                return equals < 0 ? "" : URLDecoder.decode(pair.substring(equals + 1), StandardCharsets.UTF_8);
        }
        return "";
    }

    static String quote(String text) {
        var quoted = new StringBuilder("\"");
        for (var i = 0; i < text.length(); i++) {
            var c = text.charAt(i);
            if (c == '"' || c == '\\') quoted.append('\\').append(c);
            else if (c < 0x20) quoted.append(String.format("\\u%04x", (int) c));
            else quoted.append(c);
        }
        return quoted.append('"').toString();
    }

    static void upload(HttpExchange exchange) throws IOException {
        var buffer = new byte[65536];
        long size = 0;
        var sum = 0;
        var input = exchange.getRequestBody();
        for (int count; (count = input.read(buffer)) >= 0; ) {
            size += count;
            for (var i = 0; i < count; i++) sum = (sum + (buffer[i] & 0xff)) & 0x7fffffff;
        }
        text(exchange, 200, size + ":" + sum, PLAIN);
    }

    static void file(HttpExchange exchange, String path) throws IOException {
        try (var file = new RandomAccessFile(path, "r")) {
            long size = file.length(), start = 0, end = size;
            var range = exchange.getRequestHeaders().getFirst("Range");
            var status = 200;
            if (range != null && range.startsWith("bytes=")) {
                var dash = range.indexOf('-');
                start = Long.parseLong(range.substring(6, dash));
                if (dash + 1 < range.length()) end = Long.parseLong(range.substring(dash + 1)) + 1;
                status = 206;
                exchange.getResponseHeaders().set("Content-Range", "bytes " + start + "-" + (end - 1) + "/" + size);
            }
            exchange.getResponseHeaders().set("Content-Type", "application/octet-stream");
            exchange.sendResponseHeaders(status, end - start);
            try (var output = exchange.getResponseBody()) {
                var target = Channels.newChannel(output);
                for (var at = start; at < end; )
                    at += file.getChannel().transferTo(at, end - at, target);
            }
        }
    }

    // A length of 0 is a chunked body. The thread waits for good: a virtual one costs little.
    static void events(HttpExchange exchange) throws IOException {
        exchange.getResponseHeaders().set("Content-Type", "text/event-stream");
        exchange.getResponseHeaders().set("Cache-Control", "no-cache");
        exchange.sendResponseHeaders(200, 0);
        OutputStream output = exchange.getResponseBody();
        output.write("data: ready\n\n".getBytes(StandardCharsets.US_ASCII));
        output.flush();
        try {
            Thread.sleep(Long.MAX_VALUE);
        } catch (InterruptedException stopped) {
            exchange.close();
        }
    }
}
