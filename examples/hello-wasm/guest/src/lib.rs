use atanor_sdk::{export_http, HttpHandler, Request, Response};

struct Hello;

impl HttpHandler for Hello {
    fn handle(request: Request) -> Response {
        let target = if request.query().is_empty() {
            request.path().to_string()
        } else {
            format!("{}?{}", request.path(), request.query())
        };
        Response::ok(format!("hello from wasm, you asked for {target}\n"))
    }
}

export_http!(Hello);
