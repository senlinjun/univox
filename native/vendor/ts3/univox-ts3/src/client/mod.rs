//! Native TS3 client protocol (UDP voice + control).

pub mod connection;

pub use connection::{HandshakeOptions, NotificationStream, Rows, UdpConnection};

use std::sync::Arc;
use std::time::Duration;

use univox_ts3_proto as proto;
use univox_ts3_proto::Identity;
use univox_ts3_proto::Error;

/// One connection attempt: fresh socket, `identity` + matching
/// `client_key_offset`. Does NOT retry — reconnect supervisors layer their
/// own policy on top of this.
pub async fn spawn_once(
    addr: std::net::SocketAddr,
    identity: &proto::Identity,
    opts: HandshakeOptions,
) -> Result<(Arc<UdpConnection>, u16), Error> {
    let sock = tokio::net::UdpSocket::bind("0.0.0.0:0").await?;
    sock.connect(addr).await?;
    // Force the driver to register the socket and observe writability:
    // otherwise the handshake's first try_send_to can hit a spurious
    // WouldBlock (readiness not cached yet) and the init packet is never
    // sent — the handshake then times out against a perfectly alive server.
    sock.writable().await?;
    let mut attempt_opts = opts.clone();
    // The hash-cash counter MUST match the identity sent in Init4, or
    // the server rejects the clientinit with 519.
    attempt_opts.client_key_offset = identity.counter();
    let conn = UdpConnection::spawn(sock, addr, attempt_opts, identity.key().clone()).await?;
    let clid = conn.clid;
    Ok((Arc::new(conn), clid))
}

/// Delay before retry attempt `attempt`. On the first retry after error 521
/// ("too many clones"), we immediately switch to a fresh `Identity::create()`
/// rather than waiting 2 seconds for the old identity's server-side slot.
fn retry_delay(attempt: usize, last_err: Option<&Error>) -> Duration {
    if attempt == 0 {
        return Duration::ZERO;
    }
    if attempt == 1
        && last_err.is_some_and(|e| e.is_server_err(proto::error::ids::TOO_MANY_CLONES))
    {
        return Duration::ZERO;
    }
    Duration::from_millis(2000)
}

/// Connect a client session over the native UDP protocol and return the
/// connection handle plus our assigned client id.
pub async fn connect(
    addr: std::net::SocketAddr,
    identity: &proto::Identity,
    opts: HandshakeOptions,
) -> Result<(Arc<UdpConnection>, u16), Error> {
    let mut last_err = None;
    for attempt in 0..3 {
        let delay = retry_delay(attempt, last_err.as_ref());
        if !delay.is_zero() {
            tokio::time::sleep(delay).await;
        }
        // A failed attempt can leave the identity registered as a clone;
        // retries use a fresh identity to avoid "too many clones" (521).
        let attempt_identity = if attempt == 0 {
            identity.clone()
        } else {
            Identity::create()
        };
        match spawn_once(addr, &attempt_identity, opts.clone()).await {
            Ok(pair) => return Ok(pair),
            Err(e) => {
                tracing::warn!(error = %e, "client handshake attempt failed, retrying");
                last_err = Some(e);
            }
        }
    }
    Err(last_err.unwrap_or(Error::Timeout))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_delay_skips_wait_on_first_clone_rejection() {
        let clone_err = Error::Server {
            id: proto::error::ids::TOO_MANY_CLONES,
            msg: "too many clones already connected".into(),
            extra: Vec::new(),
        };
        assert_eq!(retry_delay(0, None), Duration::ZERO);
        assert_eq!(retry_delay(1, Some(&clone_err)), Duration::ZERO);
        assert_eq!(
            retry_delay(2, Some(&clone_err)),
            Duration::from_millis(2000)
        );
        assert_eq!(
            retry_delay(1, Some(&Error::Timeout)),
            Duration::from_millis(2000)
        );
    }
}
