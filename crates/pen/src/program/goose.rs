//! Pipe adapter for the AOT session worker. The game has already passed
//! the normal module and ABI checks. Only owned bytes cross this boundary.
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::mpsc::{Receiver, Sender};
use std::time::Instant;

use anyhow::{Context, Result, ensure};

use super::{Operation, Reply};

/// Kept on the host side so a deadline can interrupt a blocked exchange.
pub(super) struct Worker(Child);

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub(super) struct Pipes {
    input: ChildStdin,
    output: ChildStdout,
}

pub(super) fn spawn(path: &Path) -> Result<(Worker, Pipes)> {
    ensure!(path.is_absolute(), "PEN_GOOSE_SESSION must name an absolute executable path");
    let mut child = Command::new(path)
        .args(["--", "run"])
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .with_context(|| format!("starting the Goose session worker {}", path.display()))?;
    let input = child.stdin.take().expect("piped stdin");
    let output = child.stdout.take().expect("piped stdout");
    Ok((Worker(child), Pipes { input, output }))
}

impl Pipes {
    fn write(&mut self, data: &[u8]) -> Result<()> {
        self.input.write_all(&u32::try_from(data.len())?.to_le_bytes())?;
        self.input.write_all(data)?;
        Ok(())
    }

    pub(super) fn run(
        mut self,
        wasm: &[u8],
        requests: Receiver<Vec<f32>>,
        replies: Sender<Reply>,
        #[cfg(feature = "devtools")] memory: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    ) -> Result<()> {
        self.write(wasm)?;
        let mut bytes = Vec::new();
        loop {
            let mut header = [0; 8];
            self.output.read_exact(&mut header).context("reading Goose session reply")?;
            let size = u32::from_le_bytes(header[..4].try_into()?) as usize;
            ensure!(size.is_multiple_of(4) && (4..=256 * 1024 * 1024).contains(&size), "bad Goose packet length");
            #[cfg(feature = "devtools")]
            {
                let pages = u32::from_le_bytes(header[4..].try_into()?) as usize;
                memory.store(pages.saturating_mul(65536), std::sync::atomic::Ordering::Relaxed);
            }
            bytes.resize(size, 0);
            self.output.read_exact(&mut bytes)?;
            let (lanes, _) = bytes.as_chunks::<4>();
            let packet = lanes.iter().copied().map(f32::from_le_bytes).collect();
            replies.send(Reply::Packet(packet, Instant::now())).map_err(|_| anyhow::anyhow!("host closed"))?;
            let request = requests.recv().context("Goose session closed")?;
            bytes.clear();
            bytes.extend(request.iter().flat_map(|lane| lane.to_le_bytes()));
            self.write(&bytes)?;
            if request.get(1) == Some(&(Operation::Stop as u8 as f32)) {
                let mut end = [0];
                ensure!(self.output.read(&mut end)? == 0, "unexpected response after Stop");
                return Ok(());
            }
        }
    }
}
