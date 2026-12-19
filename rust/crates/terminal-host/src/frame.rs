//! The herdr Core framed protocol: `[channel u32 LE][kind u8][len u32 LE][payload]`, payload at most
//! 16 MiB (herdr-core `schema/README.md`, "Framed mode"). Pure bytes in, frames out.

use crate::Error;

pub const MAX_PAYLOAD: usize = 16 * 1024 * 1024;
pub const HEADER: usize = 9;

pub const DATA: u8 = 0;
pub const CREDIT: u8 = 1;
pub const CLOSE: u8 = 2;
pub const RESIZE: u8 = 3;

#[derive(Debug, PartialEq, Eq, Clone)]
pub struct Frame {
    pub channel: u32,
    pub kind: u8,
    pub payload: Vec<u8>,
}

pub fn encode(channel: u32, kind: u8, payload: &[u8]) -> Result<Vec<u8>, Error> {
    if payload.len() > MAX_PAYLOAD {
        return Err(Error("a frame payload may not pass 16 MiB".into()));
    }
    let mut out = Vec::with_capacity(HEADER + payload.len());
    out.extend_from_slice(&channel.to_le_bytes());
    out.push(kind);
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    Ok(out)
}

/// Bytes as they arrive from the socket, cut into whole frames; a partial frame waits for the rest.
#[derive(Default)]
pub struct Decoder {
    buf: Vec<u8>,
}

impl Decoder {
    /// An error when a header announces more than 16 MiB: the stream cannot be trusted past it.
    pub fn push(&mut self, bytes: &[u8]) -> Result<Vec<Frame>, Error> {
        self.buf.extend_from_slice(bytes);
        let mut frames = Vec::new();
        let mut at = 0;
        while self.buf.len() - at >= HEADER {
            let h = &self.buf[at..at + HEADER];
            let len = u32::from_le_bytes([h[5], h[6], h[7], h[8]]) as usize;
            if len > MAX_PAYLOAD {
                return Err(Error("a frame announced more than 16 MiB".into()));
            }
            if self.buf.len() - at < HEADER + len {
                break;
            }
            frames.push(Frame {
                channel: u32::from_le_bytes([h[0], h[1], h[2], h[3]]),
                kind: h[4],
                payload: self.buf[at + HEADER..at + HEADER + len].to_vec(),
            });
            at += HEADER + len;
        }
        self.buf.drain(..at);
        Ok(frames)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_frame_is_channel_kind_length_then_payload() {
        let bytes = encode(1, DATA, b"ab").unwrap();
        assert_eq!(bytes, [1, 0, 0, 0, 0, 2, 0, 0, 0, b'a', b'b']);
    }

    #[test]
    fn frames_split_at_any_byte_come_out_whole_and_in_order() {
        let mut all = encode(0, DATA, b"{}").unwrap();
        all.extend(encode(7, CLOSE, b"").unwrap());
        all.extend(encode(7, DATA, b"xyz").unwrap());
        let mut d = Decoder::default();
        let mut got = Vec::new();
        for b in &all {
            got.extend(d.push(&[*b]).unwrap());
        }
        let want = vec![
            Frame { channel: 0, kind: DATA, payload: b"{}".to_vec() },
            Frame { channel: 7, kind: CLOSE, payload: vec![] },
            Frame { channel: 7, kind: DATA, payload: b"xyz".to_vec() },
        ];
        assert_eq!(got, want);
    }

    #[test]
    fn a_payload_over_16_mib_is_refused_both_ways() {
        assert!(encode(0, DATA, &vec![0u8; MAX_PAYLOAD + 1]).is_err());
        let mut header = vec![0, 0, 0, 0, 0];
        header.extend(((MAX_PAYLOAD + 1) as u32).to_le_bytes());
        assert!(Decoder::default().push(&header).is_err());
        let mut at_limit = vec![0, 0, 0, 0, 0];
        at_limit.extend((MAX_PAYLOAD as u32).to_le_bytes());
        assert!(Decoder::default().push(&at_limit).unwrap().is_empty());
    }
}
