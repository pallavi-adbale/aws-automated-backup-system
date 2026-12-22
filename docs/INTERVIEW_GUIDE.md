# Interview Guide & Resume Bullets — Automated Backup System (Shell Scripting)

## Resume Bullet Points (Shell Scripting Focus)
- Built an **Automated Backup & Disaster Recovery System** using **Bash shell scripting, Cron, and AWS CLI (S3 & SNS)**, creating compressed `.tar.gz` archives with configurable exclusion rules, dry-run mode, and timestamped logging.
- Hardened reliability with `set -Eeuo pipefail`, **atomic `mkdir` lockfiles** (preventing overlapping cron runs), and **`EXIT`/`ERR` traps** for automatic cleanup and failure alerting.
- Implemented **SHA-256 checksum verification** (`.sha256` + JSON manifest) and tar path-traversal checks before restore, blocking corrupted or unsafe archives.
- Automated **retention/rotation policies** (`RETENTION_DAYS` + `KEEP_LAST` safeguard) and encrypted S3 off-site uploads (`AES256`, `STANDARD_IA`), validated with end-to-end Bash tests and GitHub Actions CI.

## Common Interview Questions & Short Answers

### 1. Explain your Automated Backup System in 60 seconds.
> "I built a standalone Bash shell script scheduled via Linux Cron. It acquires an atomic lockfile so overlapping runs can't collide, compresses target directories with `tar -czf` while excluding temp/VCS files, and generates both a `.sha256` checksum and a JSON manifest. Locally, it prunes archives older than `RETENTION_DAYS` while always keeping the newest `KEEP_LAST` backups. Optionally, it uploads encrypted backups (`AES256`) to AWS S3 via the AWS CLI and sends success/failure alerts to SNS via an `ERR` trap. The `restore.sh` script verifies the SHA-256 checksum and checks for path traversal before extracting."

### 2. Why `set -Eeuo pipefail`?
- `-e`: Exit immediately when a command fails.
- `-E`: Ensures the `ERR` trap is inherited by shell functions and command substitutions.
- `-u`: Treat unset variables as errors (catches typos like `$BAKUP_DIR`).
- `-o pipefail`: A pipeline fails if *any* command in it fails, not just the last command.

### 3. Why use `mkdir` for locking instead of `touch` or `flock`?
- `touch` is **not atomic** — two processes can check existence and both create the file.
- `mkdir` is **atomic at the OS/filesystem level** on POSIX systems and works portably even where `flock` isn't installed. An `EXIT` trap removes the lock directory automatically.

### 4. How do you ensure backups aren't corrupted?
- On backup: compute SHA-256 using `sha256sum` (with `shasum -a 256` fallback) and save it to `<archive>.sha256` and `<archive>.manifest.json`.
- On restore: `restore.sh` recomputes SHA-256 and aborts immediately on mismatch.

### 5. Why both `RETENTION_DAYS` and `KEEP_LAST`?
- If cron stops running for 2 weeks during an outage, pure time-based pruning (`> 7 days`) could delete **every backup**. `KEEP_LAST` guarantees the newest `N` archives always survive.

### 6. How did you handle security & cost for cloud backups?
- **Security**: Private S3 bucket (public access blocked), versioning enabled, AES-256 server-side encryption (`--sse AES256`), and least-privilege IAM permissions.
- **Cost**: Uploads directly to `STANDARD_IA` storage class and applies retention pruning locally (can be paired with S3 lifecycle rules for Glacier/expiration).
