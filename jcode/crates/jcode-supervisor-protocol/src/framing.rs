//! NDJSON line framing: one JSON object per `\n`-terminated UTF-8 line, at
//! most [`MAX_FRAME_BYTES`] per frame (not counting the newline).

use crate::{EnvelopeError, Frame, MAX_FRAME_BYTES};

#[derive(Debug, thiserror::Error)]
pub enum FrameError {
    #[error("frame is {len} bytes, over the {MAX_FRAME_BYTES} byte limit")]
    Oversize { len: usize },
    #[error("frame contains a newline before its end")]
    EmbeddedNewline,
    #[error("invalid frame JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid frame: {0}")]
    Envelope(#[from] EnvelopeError),
}

/// Serializes `frame` as one line, newline included. Rejects frames that
/// break the envelope rules or exceed [`MAX_FRAME_BYTES`].
pub fn encode_line(frame: &Frame) -> Result<Vec<u8>, FrameError> {
    frame.validate()?;
    let mut line = serde_json::to_vec(frame)?;
    if line.len() > MAX_FRAME_BYTES {
        return Err(FrameError::Oversize { len: line.len() });
    }
    line.push(b'\n');
    Ok(line)
}

/// Parses one line. A single trailing `\n` (or `\r\n`) is allowed. Rejects
/// oversize lines, embedded newlines, invalid JSON and envelope violations.
pub fn decode_line(line: &[u8]) -> Result<Frame, FrameError> {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    if line.len() > MAX_FRAME_BYTES {
        return Err(FrameError::Oversize { len: line.len() });
    }
    if line.contains(&b'\n') {
        return Err(FrameError::EmbeddedNewline);
    }
    let frame: Frame = serde_json::from_slice(line)?;
    frame.validate()?;
    Ok(frame)
}

/// Splits a byte stream into frames. Feed bytes with [`LineBuffer::push`]
/// and drain complete frames with [`LineBuffer::next_frame`]. A partial line
/// stays buffered until its newline arrives. A line over the cap yields one
/// [`FrameError::Oversize`] and is skipped up to its newline, so the stream
/// carries on with the next frame. Blank lines are skipped.
#[derive(Debug, Default)]
pub struct LineBuffer {
    buf: Vec<u8>,
    /// True while dropping the rest of an oversize line.
    skipping: bool,
}

impl LineBuffer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&mut self, bytes: &[u8]) {
        self.buf.extend_from_slice(bytes);
    }

    /// Bytes buffered but not yet returned as a frame.
    pub fn pending(&self) -> usize {
        self.buf.len()
    }

    /// The next complete frame, an error for a bad line, or `None` when more
    /// bytes are needed.
    pub fn next_frame(&mut self) -> Option<Result<Frame, FrameError>> {
        loop {
            let newline = self.buf.iter().position(|&b| b == b'\n');
            if self.skipping {
                match newline {
                    Some(pos) => {
                        self.buf.drain(..=pos);
                        self.skipping = false;
                        continue;
                    }
                    None => {
                        self.buf.clear();
                        return None;
                    }
                }
            }
            match newline {
                Some(pos) => {
                    let line: Vec<u8> = self.buf.drain(..=pos).collect();
                    let content = &line[..pos];
                    let content = content.strip_suffix(b"\r").unwrap_or(content);
                    if content.iter().all(u8::is_ascii_whitespace) {
                        continue;
                    }
                    return Some(decode_line(content));
                }
                None if self.buf.len() > MAX_FRAME_BYTES => {
                    let len = self.buf.len();
                    self.buf.clear();
                    self.skipping = true;
                    return Some(Err(FrameError::Oversize { len }));
                }
                None => return None,
            }
        }
    }
}
