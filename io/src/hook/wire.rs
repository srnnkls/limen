//! The lines the shim and the holder exchange over the socket: the hook's frame, the
//! holder's answer, and the shim's acknowledgement once it printed it.

use serde::{Deserialize, Serialize};

/// The holder's answer to the shim.
#[derive(Debug, Serialize, Deserialize)]
pub struct ShimAnswer {
    /// What the hook prints.
    pub output: String,
}

/// The line the shim sends once it printed the answer.
pub const ACK: &str = "ack";

pub(crate) mod base64_bytes {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::{Deserialize, Deserializer, Serializer};

    pub(crate) fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(deserializer)?;
        STANDARD.decode(text).map_err(serde::de::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use crate::hook::model::{HookFrame, Provider};

    #[test]
    fn a_frame_crosses_the_socket_unchanged() {
        let sent = HookFrame {
            provider: Provider::Claude,
            session: Some("s".into()),
            server: None,
            pane: None,
            cwd: "/work".into(),
            payload: br#"{"hook_event_name":"Stop"}"#.to_vec(),
        };
        let line = serde_json::to_string(&sent).unwrap();
        assert_eq!(serde_json::from_str::<HookFrame>(&line).unwrap(), sent);
    }
}
