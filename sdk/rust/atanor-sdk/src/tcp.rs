//! Opt-in stateless TCP handler over `atanor:worker/tcp-handler@0.2.0`.
//!
//! Requires node opt-in (`wasm: [tcp: true]` / `ATANOR_WASM_TCP=true`) and a
//! ThousandIsland TCP listener route in `atanor.json`.

/// Metadata for a newly accepted TCP connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectInfo {
    /// Unique opaque connection identifier for the lifetime of the socket.
    pub connection_id: String,
    /// Name of the operator-configured listener that accepted the connection.
    pub listener: String,
    /// Remote peer IP address formatted as text (IPv4 or IPv6).
    pub peer_ip: String,
    /// Remote peer TCP port.
    pub peer_port: u16,
}

/// Connection lifecycle directive applied after [`Action::send`] is written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Directive {
    /// Keep the connection open with updated opaque state bytes.
    KeepOpen(Vec<u8>),
    /// Upgrade the connection to TLS (`tls_mode: :starttls` listener) and keep open.
    Starttls(Vec<u8>),
    /// Close the connection after flushing [`Action::send`].
    Close,
}

/// Outcome returned by [`TcpHandler::on_connect`] and [`TcpHandler::on_chunk`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Action {
    /// Bytes to write to the peer before applying `directive`.
    pub send: Vec<u8>,
    /// Next step for the connection.
    pub directive: Directive,
}

impl Action {
    /// Sends `send` bytes and keeps the connection open with `state`.
    #[must_use]
    pub fn keep_open(send: impl Into<Vec<u8>>, state: impl Into<Vec<u8>>) -> Self {
        Self {
            send: send.into(),
            directive: Directive::KeepOpen(state.into()),
        }
    }

    /// Sends nothing and keeps the connection open with `state`.
    #[must_use]
    pub fn continue_with(state: impl Into<Vec<u8>>) -> Self {
        Self::keep_open(Vec::new(), state)
    }

    /// Sends `send` bytes, upgrades the socket to TLS, and keeps open with `state`.
    #[must_use]
    pub fn starttls(send: impl Into<Vec<u8>>, state: impl Into<Vec<u8>>) -> Self {
        Self {
            send: send.into(),
            directive: Directive::Starttls(state.into()),
        }
    }

    /// Sends `send` bytes and then closes the connection.
    #[must_use]
    pub fn close(send: impl Into<Vec<u8>>) -> Self {
        Self {
            send: send.into(),
            directive: Directive::Close,
        }
    }

    /// Closes the connection without writing any additional bytes.
    #[must_use]
    pub fn close_quiet() -> Self {
        Self::close(Vec::new())
    }
}

/// Reason a TCP connection ended, delivered to [`TcpHandler::on_close`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CloseReason {
    Peer,
    Timeout,
    Shutdown,
    Error,
    Worker,
}

/// Trait implemented by workers serving opt-in stateless TCP connections
/// (`atanor:worker/tcp-handler@0.2.0`).
///
/// Export with [`crate::export_tcp!`].
pub trait TcpHandler {
    /// Called when a TCP connection is accepted on a claimed listener.
    fn on_connect(info: ConnectInfo) -> Result<Action, String>;

    /// Called when a chunk of bytes arrives with the opaque `state` from the previous callback.
    fn on_chunk(connection_id: String, data: Vec<u8>, state: Vec<u8>) -> Result<Action, String>;

    /// Best-effort cleanup callback when the connection closes. Defaults to a no-op.
    fn on_close(_connection_id: String, _state: Vec<u8>, _reason: CloseReason) {}
}

/// Exports `atanor:worker/tcp-handler@0.2.0` for a type implementing [`TcpHandler`].
#[macro_export]
macro_rules! export_tcp {
    ($ty:ty) => {
        const _: () = {
            struct __AtanorTcpExport;
            impl $crate::tcp::__private::handler_bindings::exports::atanor::worker::tcp_handler::Guest
                for __AtanorTcpExport
            {
                fn on_connect(
                    info: $crate::tcp::__private::handler_bindings::exports::atanor::worker::tcp_handler::ConnectInfo,
                ) -> ::std::result::Result<
                    $crate::tcp::__private::handler_bindings::exports::atanor::worker::tcp_handler::Action,
                    ::std::string::String,
                > {
                    $crate::tcp::__private::dispatch_on_connect::<$ty>(info)
                }

                fn on_chunk(
                    connection_id: ::std::string::String,
                    data: ::std::vec::Vec<u8>,
                    state: ::std::vec::Vec<u8>,
                ) -> ::std::result::Result<
                    $crate::tcp::__private::handler_bindings::exports::atanor::worker::tcp_handler::Action,
                    ::std::string::String,
                > {
                    $crate::tcp::__private::dispatch_on_chunk::<$ty>(connection_id, data, state)
                }

                fn on_close(
                    connection_id: ::std::string::String,
                    state: ::std::vec::Vec<u8>,
                    reason: $crate::tcp::__private::handler_bindings::exports::atanor::worker::tcp_handler::CloseReason,
                ) {
                    $crate::tcp::__private::dispatch_on_close::<$ty>(connection_id, state, reason);
                }
            }
            $crate::tcp::__private::handler_bindings::export_tcp_raw!(
                __AtanorTcpExport with_types_in $crate::tcp::__private::handler_bindings
            );
        };
    };
}

/// Internal WIT bindings and dispatch plumbing for [`export_tcp!`].
#[doc(hidden)]
pub mod __private {
    use super::*;

    #[allow(
        clippy::all,
        clippy::pedantic,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::undocumented_unsafe_blocks,
        clippy::missing_safety_doc,
        clippy::multiple_unsafe_ops_per_block,
        clippy::unnecessary_safety_comment,
        unsafe_op_in_unsafe_fn,
        dead_code,
        reason = "generated by wit-bindgen from wit/v0.2/worker/tcp-handler.wit"
    )]
    pub mod handler_bindings {
        wit_bindgen::generate!({
            path: ["../../../wit/v0.2/worker"],
            inline: "
                package atanor:sdk-tcp-handler;
                world tcp-handler-export {
                    export atanor:worker/tcp-handler@0.2.0;
                }
            ",
            world: "tcp-handler-export",
            generate_all,
            pub_export_macro: true,
            export_macro_name: "export_tcp_raw",
            runtime_path: "::atanor_sdk::__private::wit_bindgen::rt",
        });
    }

    use handler_bindings::exports::atanor::worker::tcp_handler as raw;

    fn to_raw_action(action: Action) -> raw::Action {
        raw::Action {
            send: action.send,
            directive: match action.directive {
                Directive::KeepOpen(state) => raw::Directive::KeepOpen(state),
                Directive::Starttls(state) => raw::Directive::Starttls(state),
                Directive::Close => raw::Directive::Close,
            },
        }
    }

    pub fn dispatch_on_connect<T: TcpHandler>(
        info: raw::ConnectInfo,
    ) -> Result<raw::Action, String> {
        let info = ConnectInfo {
            connection_id: info.connection_id,
            listener: info.listener,
            peer_ip: info.peer_ip,
            peer_port: info.peer_port,
        };
        T::on_connect(info).map(to_raw_action)
    }

    pub fn dispatch_on_chunk<T: TcpHandler>(
        connection_id: String,
        data: Vec<u8>,
        state: Vec<u8>,
    ) -> Result<raw::Action, String> {
        T::on_chunk(connection_id, data, state).map(to_raw_action)
    }

    pub fn dispatch_on_close<T: TcpHandler>(
        connection_id: String,
        state: Vec<u8>,
        reason: raw::CloseReason,
    ) {
        let reason = match reason {
            raw::CloseReason::Peer => CloseReason::Peer,
            raw::CloseReason::Timeout => CloseReason::Timeout,
            raw::CloseReason::Shutdown => CloseReason::Shutdown,
            raw::CloseReason::Error => CloseReason::Error,
            raw::CloseReason::Worker => CloseReason::Worker,
        };
        T::on_close(connection_id, state, reason);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tcp_action_builders() {
        let open = Action::keep_open(b"READY\r\n", b"state");
        assert_eq!(open.send, b"READY\r\n");
        assert_eq!(open.directive, Directive::KeepOpen(b"state".to_vec()));

        let cont = Action::continue_with(b"buf");
        assert!(cont.send.is_empty());
        assert_eq!(cont.directive, Directive::KeepOpen(b"buf".to_vec()));

        let tls = Action::starttls(b"220 TLS\r\n", Vec::new());
        assert_eq!(tls.send, b"220 TLS\r\n");
        assert_eq!(tls.directive, Directive::Starttls(Vec::new()));

        let close = Action::close(b"BYE\r\n");
        assert_eq!(close.send, b"BYE\r\n");
        assert_eq!(close.directive, Directive::Close);

        let quiet = Action::close_quiet();
        assert!(quiet.send.is_empty());
        assert_eq!(quiet.directive, Directive::Close);
    }
}
