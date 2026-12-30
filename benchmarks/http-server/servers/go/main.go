// The benchmark's server on net/http, a goroutine for each connection, on GOMAXPROCS threads.
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
)

type greeting struct {
	Message string `json:"message"`
	Name    string `json:"name"`
	ID      string `json:"id"`
}

func text(response http.ResponseWriter, status int, body []byte, kind string) {
	response.Header().Set("Content-Type", kind)
	response.Header().Set("Content-Length", strconv.Itoa(len(body)))
	response.WriteHeader(status)
	response.Write(body)
}

const plain = "text/plain; charset=utf-8"

func upload(response http.ResponseWriter, request *http.Request) {
	buffer := make([]byte, 65536)
	size, sum := 0, uint32(0)
	for {
		count, err := request.Body.Read(buffer)
		size += count
		for _, value := range buffer[:count] {
			sum = (sum + uint32(value)) & 0x7fffffff
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return
		}
	}
	text(response, 200, fmt.Appendf(nil, "%d:%d", size, sum), plain)
}

// ServeContent answers Range and If-* itself.
func sendFile(response http.ResponseWriter, request *http.Request, path string) {
	file, err := os.Open(path)
	if err != nil {
		http.NotFound(response, request)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		http.NotFound(response, request)
		return
	}
	response.Header().Set("Content-Type", "application/octet-stream")
	http.ServeContent(response, request, "", info.ModTime(), file)
}

func events(response http.ResponseWriter, request *http.Request) {
	response.Header().Set("Content-Type", "text/event-stream")
	response.Header().Set("Cache-Control", "no-cache")
	io.WriteString(response, "data: ready\n\n")
	response.(http.Flusher).Flush()
	<-request.Context().Done()
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: http-server-bench FILE")
		os.Exit(2)
	}
	path := os.Args[1]
	handler := http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/plaintext":
			text(response, 200, []byte("Hello, World!"), plain)
		case "/json":
			body, _ := json.Marshal(greeting{"Hello, World!", request.URL.Query().Get("name"), request.Header.Get("X-Request-Id")})
			text(response, 200, body, "application/json")
		case "/upload":
			upload(response, request)
		case "/file":
			sendFile(response, request, path)
		case "/events":
			events(response, request)
		default:
			text(response, 404, []byte("not found"), plain)
		}
	})
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	fmt.Printf("PORT %d\n", listener.Addr().(*net.TCPAddr).Port)
	panic(http.Serve(listener, handler))
}
