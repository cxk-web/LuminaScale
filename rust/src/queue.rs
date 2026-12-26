use crate::types::*;
use anyhow::{ensure, Result};
use rusqlite::{params, Connection, TransactionBehavior};
use std::{path::Path, time::Duration};

pub struct BatchQueueStore {
    db: Connection,
}
impl BatchQueueStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let db = Connection::open(path)?;
        db.busy_timeout(Duration::from_secs(5))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS jobs(id TEXT PRIMARY KEY NOT NULL, position INTEGER NOT NULL, body TEXT NOT NULL);
 CREATE INDEX IF NOT EXISTS job_order ON jobs(position);")?;
        Ok(Self { db })
    }
    pub fn enqueue(&self, job: &BatchJob) -> Result<()> {
        ensure!(!job.id.is_empty(), "Empty job ID");
        self.db.execute("INSERT INTO jobs(id,position,body) SELECT ?1,COALESCE(MAX(position),-1)+1,?2 FROM jobs",params![job.id,serde_json::to_string(job)?])?;
        Ok(())
    }
    fn read(db: &Connection) -> Result<Vec<BatchJob>> {
        let mut stmt = db.prepare("SELECT body FROM jobs ORDER BY position,id")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
    }
    pub fn list_jobs(&self) -> Result<Vec<BatchJob>> {
        Self::read(&self.db)
    }
    fn save(db: &Connection, job: &mut BatchJob) -> Result<()> {
        job.updated_at = chrono::Utc::now().to_rfc3339();
        db.execute(
            "UPDATE jobs SET body=?1 WHERE id=?2",
            params![serde_json::to_string(job)?, job.id],
        )?;
        Ok(())
    }
    fn mutate(&mut self, id: &str, f: impl FnOnce(&mut BatchJob) -> Result<()>) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let text: String = tx.query_row("SELECT body FROM jobs WHERE id=?1", [id], |r| r.get(0))?;
        let mut job = serde_json::from_str(&text)?;
        f(&mut job)?;
        Self::save(&tx, &mut job)?;
        tx.commit()?;
        Ok(())
    }
    pub fn update_status(&mut self, id: &str, status: JobStatus) -> Result<()> {
        self.mutate(id, |j| {
            j.status = status;
            if status == JobStatus::Completed {
                j.progress = 1.;
            }
            if status != JobStatus::Running {
                j.current_fps = 0.;
                j.eta_seconds = None;
            }
            if status != JobStatus::Failed {
                j.error_message = None;
            }
            Ok(())
        })
    }
    pub fn update_chunk_checkpoint(&mut self, id: &str, completed: u32, total: u32) -> Result<()> {
        ensure!(completed <= total, "Invalid chunk count");
        self.mutate(id, |j| {
            j.completed_chunks = completed;
            j.total_chunks = total;
            j.progress = completed as f32 / total.max(1) as f32;
            Ok(())
        })
    }
    /// Replace the complete order atomically. Reject stale or duplicate IDs.
    pub fn reorder(&mut self, ids: &[String]) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: usize = tx.query_row("SELECT COUNT(*) FROM jobs", [], |r| r.get(0))?;
        ensure!(count == ids.len(), "Queue changed");
        let mut seen = std::collections::HashSet::new();
        for (pos, id) in ids.iter().enumerate() {
            ensure!(
                seen.insert(id)
                    && tx.execute("UPDATE jobs SET position=?1 WHERE id=?2", params![pos, id])?
                        == 1,
                "Unknown or repeated job: {id}"
            );
        }
        tx.commit()?;
        Ok(())
    }
    pub fn remove(&self, id: &str) -> Result<bool> {
        Ok(self.db.execute("DELETE FROM jobs WHERE id=?1", [id])? > 0)
    }
    pub fn clear_completed(&self) -> Result<usize> {
        Ok(self.db.execute(
            "DELETE FROM jobs WHERE json_extract(body,'$.status')='Completed'",
            [],
        )?)
    }
    /// Call once at startup after taking ownership of the worker queue.
    pub fn recover_interrupted_jobs(&mut self) -> Result<usize> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut count = 0;
        for mut job in Self::read(&tx)? {
            if job.status == JobStatus::Running {
                job.status = JobStatus::Paused;
                job.current_fps = 0.;
                job.eta_seconds = None;
                Self::save(&tx, &mut job)?;
                count += 1;
            }
        }
        tx.commit()?;
        Ok(count)
    }
}
