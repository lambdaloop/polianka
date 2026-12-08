use anyhow::Result;
use std::path::PathBuf;

use crate::storage;

pub(super) fn queue_path() -> Result<PathBuf> {
    let dir = storage::jcode_dir()?.join("ambient");
    storage::ensure_dir(&dir)?;
    Ok(dir.join("queue.json"))
}
