//! The benchmark's server on hyper 1.x, on a current-thread tokio runtime, or on HTTP_BENCH_WORKERS threads' runtime.
use std::io::SeekFrom;
use std::sync::Arc;

use bytes::Bytes;
use futures_util::{stream, StreamExt, TryStreamExt};
use http_body_util::{combinators::UnsyncBoxBody, BodyExt, Full, StreamBody};
use hyper::body::{Frame, Incoming};
use hyper::{header, server::conn::http1, service::service_fn, Request, Response};
use hyper_util::rt::TokioIo;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;

type Body = UnsyncBoxBody<Bytes, std::io::Error>;

#[derive(serde::Serialize)]
struct Greeting<'a> {
    message: &'a str,
    name: &'a str,
    id: &'a str,
}

fn text(status: u16, body: impl Into<Bytes>, kind: &'static str) -> Response<Body> {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, kind)
        .body(Full::new(body.into()).map_err(|never| match never {}).boxed_unsync())
        .unwrap()
}

const PLAIN: &str = "text/plain; charset=utf-8";

async fn send_file(request: &Request<Incoming>, path: &str) -> std::io::Result<Response<Body>> {
    let mut file = tokio::fs::File::open(path).await?;
    let size = file.metadata().await?.len();
    let range = request
        .headers()
        .get(header::RANGE)
        .and_then(|value| value.to_str().ok()?.strip_prefix("bytes=")?.split_once('-'));
    let start: u64 = range.and_then(|(start, _)| start.parse().ok()).unwrap_or(0);
    let end = range.and_then(|(_, end)| end.parse().ok()).map_or(size, |last: u64| last + 1);
    file.seek(SeekFrom::Start(start)).await?;
    let mut response = Response::builder()
        .status(if range.is_some() { 206 } else { 200 })
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CONTENT_LENGTH, end - start);
    if range.is_some() {
        response = response.header(header::CONTENT_RANGE, format!("bytes {start}-{}/{size}", end - 1));
    }
    let chunks = ReaderStream::with_capacity(file.take(end - start), 65536).map_ok(Frame::data);
    Ok(response.body(StreamBody::new(chunks).boxed_unsync()).unwrap())
}

async fn handle(mut request: Request<Incoming>, path: Arc<str>) -> Result<Response<Body>, std::io::Error> {
    Ok(match request.uri().path() {
        "/plaintext" => text(200, "Hello, World!", PLAIN),
        "/json" => {
            let query = request.uri().query().unwrap_or("");
            let name = form_urlencoded::parse(query.as_bytes()).find(|(key, _)| key == "name");
            let id = request.headers().get("x-request-id").and_then(|value| value.to_str().ok());
            let greeting = Greeting {
                message: "Hello, World!",
                name: name.as_ref().map_or("", |(_, value)| value),
                id: id.unwrap_or(""),
            };
            text(200, serde_json::to_vec(&greeting)?, "application/json")
        }
        "/upload" => {
            let (mut size, mut sum) = (0usize, 0u32);
            while let Some(frame) = request.body_mut().frame().await {
                if let Ok(chunk) = frame.map_err(std::io::Error::other)?.into_data() {
                    size += chunk.len();
                    for byte in chunk.iter() {
                        sum = (sum + u32::from(*byte)) & 0x7fff_ffff;
                    }
                }
            }
            text(200, format!("{size}:{sum}"), PLAIN)
        }
        "/file" => send_file(&request, &path).await?,
        "/events" => {
            let first = stream::iter([Ok(Frame::data(Bytes::from_static(b"data: ready\n\n")))]);
            Response::builder()
                .header(header::CONTENT_TYPE, "text/event-stream")
                .header(header::CACHE_CONTROL, "no-cache")
                .body(StreamBody::new(first.chain(stream::pending())).boxed_unsync())
                .unwrap()
        }
        _ => text(404, "not found", PLAIN),
    })
}

async fn serve(path: Arc<str>) -> std::io::Result<()> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    println!("PORT {}", listener.local_addr()?.port());
    loop {
        let (socket, _) = listener.accept().await?;
        socket.set_nodelay(true)?;
        let path = path.clone();
        tokio::spawn(async move {
            let service = service_fn(move |request| handle(request, path.clone()));
            // An error here is the client's disconnect.
            let _ = http1::Builder::new().serve_connection(TokioIo::new(socket), service).await;
        });
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let path = std::env::args().nth(1).ok_or("usage: http-server-bench FILE")?.into();
    let workers = std::env::var("HTTP_BENCH_WORKERS").map_or(Ok(1), |count| count.parse())?;
    let mut builder = if workers > 1 {
        tokio::runtime::Builder::new_multi_thread()
    } else {
        tokio::runtime::Builder::new_current_thread()
    };
    let runtime = builder.worker_threads(workers).enable_all().build()?;
    // Spawned, as a multi-threaded runtime runs what it blocks on outside its workers.
    Ok(runtime.block_on(async { tokio::spawn(serve(path)).await })??)
}
