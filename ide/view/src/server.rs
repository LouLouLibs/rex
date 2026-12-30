//! WebSocket connections to this machine's Rex server, over its Unix socket. Nothing else: no network.

use anyhow::{Context, Result, bail};
use tokio::net::UnixStream;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, http::HeaderValue};

#[derive(Clone, Debug)]
pub struct Server(String);

impl Server {
    pub fn resolve() -> Result<Self> {
        match std::env::var("REX_SERVER").ok().filter(|s| !s.is_empty()) {
            Some(name) => {
                let path = name.strip_prefix("unix://").unwrap_or(&name);
                if !path.starts_with('/') || path.contains('%') {
                    bail!("REX_SERVER={name}: only a plain socket path is supported");
                }
                Ok(Server(path.to_owned()))
            }
            None => {
                let runtime = std::env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| format!("/run/user/{}", unsafe { libc::getuid() }));
                Ok(Server(format!("{runtime}/rex/server.sock")))
            }
        }
    }

    pub async fn websocket(&self, path: &str, protocol: &'static str) -> Result<WebSocketStream<UnixStream>> {
        let (stream, url) = self.connect(path).await?;
        let mut request = url.into_client_request()?;
        request.headers_mut().insert("Sec-WebSocket-Protocol", HeaderValue::from_static(protocol));
        let (socket, _) = tokio_tungstenite::client_async(request, stream).await.context("WebSocket handshake failed")?;
        Ok(socket)
    }

    pub async fn connect(&self, path: &str) -> Result<(UnixStream, String)> {
        let stream = UnixStream::connect(&self.0).await.with_context(|| format!("{} (is the Rex server running?)", self.0))?;
        Ok((stream, format!("ws://localhost{path}")))
    }
}

impl std::fmt::Display for Server {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}
