//! What a sound clip's header says of it before any of it is decoded: its
//! rate, channels and length, for PCM WAV and Ogg Opus, the formats the
//! game's sounds come in. Both hosts decide by it which clips stream
//! ([`streams`]): those too long to hold decoded play as they decode.

/// Clips longer than this many seconds stream: only their bytes stay in
/// memory, and they decode as they play.
pub const STREAM_SECONDS: f64 = 12.0;

/// A clip as its header has it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Header {
    /// Its length in frames at its own rate.
    pub frames: u64,
    pub rate: u32,
    pub channels: u16,
}

impl Header {
    pub fn seconds(&self) -> f64 {
        self.frames as f64 / f64::from(self.rate)
    }
}

fn u16_at(bytes: &[u8], at: usize) -> Option<u16> {
    let end = at.checked_add(2)?;
    Some(u16::from_le_bytes(bytes.get(at..end)?.try_into().ok()?))
}

fn u32_at(bytes: &[u8], at: usize) -> Option<u32> {
    let end = at.checked_add(4)?;
    Some(u32::from_le_bytes(bytes.get(at..end)?.try_into().ok()?))
}

/// A RIFF WAVE file's `fmt ` and `data` chunks.
fn wav(bytes: &[u8]) -> Option<Header> {
    if bytes.get(..4)? != b"RIFF" || bytes.get(8..12)? != b"WAVE" {
        return None;
    }
    let (mut at, mut format, mut data): (usize, _, _) = (12, None, None);
    while let (Some(id), Some(size)) =
        (at.checked_add(4).and_then(|end| bytes.get(at..end)), at.checked_add(4).and_then(|pos| u32_at(bytes, pos)))
    {
        let size = usize::try_from(size).ok()?;
        let body = at.checked_add(8)?;
        match id {
            b"fmt " => {
                format = Some((
                    u16_at(bytes, at.checked_add(10)?)?,
                    u32_at(bytes, at.checked_add(12)?)?,
                    u16_at(bytes, at.checked_add(20)?)?,
                ))
            }
            // A data chunk may claim more than the file holds.
            b"data" => data = Some(size.min(bytes.len().saturating_sub(body))),
            _ => {}
        }
        let Some(next) = body.checked_add(size).and_then(|end| end.checked_add(size % 2)) else {
            break;
        };
        at = next;
    }
    let ((channels, rate, block), data) = (format?, data?);
    (block > 0 && rate > 0).then(|| Header { frames: (data / usize::from(block)) as u64, rate, channels })
}

/// An Ogg Opus stream's head, and the granule position of its last page.
fn opus(bytes: &[u8]) -> Option<Header> {
    if bytes.get(..4)? != b"OggS" {
        return None;
    }
    let (mut at, mut head, mut granule): (usize, _, _) = (0, None, None);
    while let Some(page) =
        at.checked_add(27).and_then(|end| bytes.get(at..end)).filter(|page| page.starts_with(b"OggS"))
    {
        let segments = usize::from(page[26]);
        let table_start = at.checked_add(27)?;
        let body = table_start.checked_add(segments)?;
        let table = bytes.get(table_start..body)?;
        if head.is_none() && body.checked_add(8).and_then(|end| bytes.get(body..end)) == Some(b"OpusHead") {
            head = Some((u16::from(*bytes.get(body.checked_add(9)?)?), u16_at(bytes, body.checked_add(10)?)?));
        }
        let position = u64::from_le_bytes(page[6..14].try_into().ok()?);
        if position != u64::MAX {
            granule = Some(position);
        }
        let payload = table.iter().try_fold(0usize, |acc, &size| acc.checked_add(usize::from(size)))?;
        let Some(next) = body.checked_add(payload) else {
            break;
        };
        at = next;
    }
    let (channels, pre_skip) = head?;
    Some(Header { frames: granule?.checked_sub(u64::from(pre_skip))?, rate: 48_000, channels })
}

/// The clip's header, if it is a PCM WAV or Ogg Opus clip.
pub fn header(bytes: &[u8]) -> Option<Header> {
    wav(bytes).or_else(|| opus(bytes))
}

/// Whether the clip streams: it is longer than STREAM_SECONDS.
pub fn streams(bytes: &[u8]) -> bool {
    header(bytes).is_some_and(|header| header.seconds() > STREAM_SECONDS)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wav_bytes(rate: u32, channels: u16, frames: u32, extra_chunk: bool) -> Vec<u8> {
        let block = channels * 2;
        let size = frames * u32::from(block);
        let mut bytes = b"RIFF\0\0\0\0WAVEfmt ".to_vec();
        bytes.extend_from_slice(&16u32.to_le_bytes());
        bytes.extend_from_slice(&1u16.to_le_bytes());
        bytes.extend_from_slice(&channels.to_le_bytes());
        bytes.extend_from_slice(&rate.to_le_bytes());
        bytes.extend_from_slice(&(rate * u32::from(block)).to_le_bytes());
        bytes.extend_from_slice(&block.to_le_bytes());
        bytes.extend_from_slice(&16u16.to_le_bytes());
        if extra_chunk {
            bytes.extend_from_slice(b"LIST\x03\0\0\0abc\0");
        }
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&size.to_le_bytes());
        bytes.resize(bytes.len() + size as usize, 0);
        bytes
    }

    #[test]
    fn wav_headers_say_how_long() {
        let header = super::header(&wav_bytes(22_050, 2, 1000, true)).unwrap();
        assert_eq!(header, Header { frames: 1000, rate: 22_050, channels: 2 });
        assert!(!streams(&wav_bytes(22_050, 1, 22_050 * 12, false)));
        assert!(streams(&wav_bytes(22_050, 1, 22_050 * 12 + 1, false)));
        // A data chunk claiming more than the file holds is as long as it is.
        let mut cut = wav_bytes(48_000, 1, 100, false);
        cut.truncate(cut.len() - 50);
        // A malformed chunk size at u32::MAX must not overflow or loop forever on 32-bit targets.
        let mut huge = b"RIFF\0\0\0\0WAVEJUNK\xff\xff\xff\xff".to_vec();
        assert_eq!(super::header(&huge), None);
        huge.extend_from_slice(b"data\xff\xff\xff\xff");
        assert_eq!(super::header(&huge), None);
        assert_eq!(super::header(&cut).unwrap().frames, 75);
        assert_eq!(super::header(b"not a clip"), None);
    }

    /// A quarter second of Ogg Opus: its head's channels, and its last
    /// granule less its pre-skip.
    #[test]
    fn opus_headers_say_how_long() {
        let header = super::header(include_bytes!("../../pen/src/audio/testdata/tone.opus")).unwrap();
        assert_eq!(header, Header { frames: 12_000, rate: 48_000, channels: 2 });
        assert!(!streams(include_bytes!("../../pen/src/audio/testdata/tone.opus")));
    }
}
