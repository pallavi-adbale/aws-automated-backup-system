<div align="center">

# Automated Linux Backup System (Bash + AWS)

**Production-style, automated server backup and disaster recovery pipeline built with standalone Bash scripting, Linux Cron, AWS S3, least-privilege IAM, and SNS email alerting.**

[![Bash](https://img.shields.io/badge/Bash-5.1+-4EAA25?style=for-the-badge&logo=gnubash&logoColor=white)](scripts/backup.sh)
[![Linux Cron](https://img.shields.io/badge/Scheduler-Cron-FCC624?style=for-the-badge&logo=linux&logoColor=black)](scripts/setup-cron.sh)
[![AWS S3](https://img.shields.io/badge/AWS-S3-569A31?style=for-the-badge&logo=amazons3&logoColor=white)](#optional-aws-setup)
[![AWS IAM](https://img.shields.io/badge/AWS-IAM-DD344C?style=for-the-badge&logo=amazoniam&logoColor=white)](iam/backup-iam-policy.json)
[![AWS SNS](https://img.shields.io/badge/AWS-SNS-FF4F8B?style=for-the-badge&logo=amazonsns&logoColor=white)](#optional-aws-setup)
[![CI](https://img.shields.io/badge/GitHub_Actions-CI-2088FF?style=for-the-badge&logo=githubactions&logoColor=white)](.github/workflows/ci.yml)

[Architecture](#-architecture) • [Features](#-features) • [Screenshots](#-screenshots) • [Quick Start](#-quick-start) • [AWS Setup](#-optional-aws-setup) • [Project Structure](#-project-structure)

</div>

---

## 📌 Overview

Servers fail, files get overwritten, and silent backup corruption is worse than having no backup at all. This project solves that with a **zero-dependency Bash backup pipeline** that:

- Compresses target directories into timestamped `.tar.gz` archives (excluding junk like `.git`, `node_modules`, `*.tmp`, `*.log`).
- Generates a **SHA-256 checksum** (`.sha256`) and a **JSON metadata manifest** (`.manifest.json`) for every archive.
- Prevents overlapping cron executions using an **atomic `mkdir` lockfile**.
- Enforces **smart retention pruning** (deletes archives older than `RETENTION_DAYS` while always keeping the newest `KEEP_LAST`).
- Replicates encrypted archives (`AES256`, `STANDARD_IA`) to **AWS S3** and sends real-time **AWS SNS** success/failure email alerts via `ERR` traps.
- Verifies checksum integrity and blocks path-traversal (`../`) entries before restoring.

---

## 🏗️ Architecture

```mermaid
flowchart TB
    subgraph HOST["Linux Server / WSL Host"]
        direction LR
        DATA[("Source Data<br/>(/var/www, DB dumps)")]
        CRON["Cron Scheduler<br/>(Daily 02:00 AM)"]
        CONF["config/backup.conf"]
    end

    subgraph ENGINE["Backup Pipeline (scripts/backup.sh)"]
        direction LR
        LOCK["1. Atomic Lock<br/>(mkdir lockfile)"]
        TAR["2. Compress<br/>(tar -czf + excludes)"]
        HASH["3. Integrity Proof<br/>(.sha256 + manifest.json)"]
        ROTATE["4. Retention Pruning<br/>(Days + Keep-Last)"]
        LOG["Structured Logs<br/>(logs/backup.log)"]
        LOCK --> TAR --> HASH --> ROTATE --> LOG
    end

    subgraph AWS["AWS Cloud (us-east-2)"]
        direction LR
        IAM["IAM Policy<br/>(Least Privilege)"]
        S3[("Amazon S3 Bucket<br/>(Private + Versioning<br/>AES256 + STANDARD_IA)")]
        SNS["Amazon SNS Topic<br/>(Success / ERR Trap)"]
        GMAIL["Email Alert<br/>(Inbox Notification)"]
        SNS --> GMAIL
    end

    subgraph DR["Verification & Restore (scripts/restore.sh)"]
        direction LR
        VERIFY["SHA-256 Checksum<br/>Verification"]
        SAFE["Path-Traversal Guard<br/>(Blocks ../ and /)"]
        OUT[("Restored Data")]
        VERIFY --> SAFE --> OUT
    end

    CRON --> LOCK
    CONF -.-> LOCK
    DATA --> TAR
    HASH -->|"aws s3 cp"| S3
    HASH -.->|"Success / ERR trap"| SNS
    IAM -.->|"Scoped Access"| S3
    IAM -.->|"sns:Publish"| SNS
    S3 --> VERIFY
    ROTATE -.->|"Local Copy"| VERIFY

    classDef host fill:#1e293b,stroke:#64748b,color:#f8fafc,stroke-width:1px
    classDef engine fill:#0f2942,stroke:#38bdf8,color:#f0f9ff,stroke-width:1px
    classDef aws fill:#2d1f0e,stroke:#f59e0b,color:#fffbeb,stroke-width:1px
    classDef dr fill:#0e2f24,stroke:#34d399,color:#ecfdf5,stroke-width:1px

    class HOST host
    class ENGINE engine
    class AWS aws
    class DR dr
```

---

## ✨ Features

| Category | Capability | How It Works |
|---|---|---|
| **Reliability** | Strict error handling | `set -Eeuo pipefail` with `EXIT` cleanup trap & `ERR` failure alert trap |
| **Concurrency** | Overlap prevention | Atomic `mkdir` lock directory stops parallel cron jobs from colliding |
| **Integrity** | Tamper detection | Generates `.sha256` + `.manifest.json`; `restore.sh` aborts on mismatch |
| **Security** | Safe extraction | Scans archive entries to block absolute paths (`/`) and `..` traversal |
| **Cost Control** | Smart retention | Deletes archives older than `RETENTION_DAYS` while protecting `KEEP_LAST` |
| **Cloud Backup** | Encrypted S3 upload | Optional `aws s3 cp --sse AES256 --storage-class STANDARD_IA` |
| **Access Control** | Least-privilege IAM | Scoped strictly to `backups/*` objects and a single SNS topic ARN |
| **Observability** | Alerts & logging | Timestamped logs in `logs/backup.log` + SNS email notifications |
| **Safety** | Dry-run mode | `--dry-run` previews actions without creating or deleting any files |
| **Automation** | Idempotent Cron | `setup-cron.sh` installs, views (`--show`), or removes (`--remove`) jobs |

---

## 📸 Screenshots

All screenshots below are captured from real end-to-end executions on **WSL GNU Bash + AWS (`us-east-2`)**.

### Local Pipeline Execution & Automated Tests

| End-to-End Bash Test Suite (`5/5 PASS`) | Live Backup, S3 Upload & SNS Alert |
| :---: | :---: |
| ![Bash Test Suite](screenshots/01-bash-tests.png) | ![Backup Run Output](screenshots/02-backup-run.png) |

### AWS S3 Storage & Security

| S3 `backups/` Objects (`.tar.gz` in `Standard-IA`) | S3 Object Ownership & Disabled Public ACLs |
| :---: | :---: |
| ![S3 Backup Objects](screenshots/03-s3-bucket.png) | ![S3 Security Settings](screenshots/04-s3-versioning-security.png) |

### IAM Least-Privilege Policy & SNS Alerting

| Customer-Managed IAM Policy | Confirmed SNS Email Subscription |
| :---: | :---: |
| ![IAM Policy Created](screenshots/05-iam-policy.png) | ![SNS Subscription Confirmed](screenshots/06-sns-subscription.png) |

### Real Gmail Alert & Integrity Verification

| `[BACKUP SUCCESS]` Email Notification | List, Verify, Restore & Tamper Detection |
| :---: | :---: |
| ![SNS Backup Success Email](screenshots/07-sns-email-alert.png) | ![Verify Restore and Tamper Detection](screenshots/08-verify-restore.png) |

---

## 🚀 Quick Start

### Prerequisites
- Linux, macOS, or **WSL (Bash 4+)**
- Standard utilities: `tar`, `gzip`, `sha256sum` (or `shasum`), `find`, `awk`, `sed`
- *(Optional)* AWS CLI v2 for S3 off-site uploads and SNS alerts

### 1. Run End-to-End Tests
```bash
bash -n scripts/backup.sh scripts/restore.sh scripts/setup-cron.sh scripts/test-bash.sh
bash scripts/test-bash.sh
```

### 2. Preview a Backup (Dry Run)
```bash
bash scripts/backup.sh --source ./src --dest ./backups --prefix demo --dry-run
```

### 3. Run a Local Backup
```bash
bash scripts/backup.sh \
  --source ./src \
  --dest ./backups \
  --prefix prod \
  --retention-days 7 \
  --keep-last 5
```

This creates three files inside `./backups/`:
```text
prod_YYYYMMDD_HHMMSS.tar.gz          # Compressed archive
prod_YYYYMMDD_HHMMSS.tar.gz.sha256   # SHA-256 checksum
prod_YYYYMMDD_HHMMSS.manifest.json   # Size, file count, sources, timestamp
```

### 4. List, Verify & Restore
```bash
# List available backups and checksum status
bash scripts/restore.sh list ./backups

# Verify SHA-256 integrity
bash scripts/restore.sh verify ./backups/<archive>.tar.gz

# Verify checksum, validate paths, and restore safely
bash scripts/restore.sh restore ./backups/<archive>.tar.gz ./restored
```

### 5. Automate Daily Runs with Cron
```bash
cp config/backup.conf.example config/backup.conf
# Edit BACKUP_SOURCES (and optional S3_BUCKET / SNS_TOPIC_ARN)
chmod +x scripts/*.sh

./scripts/setup-cron.sh "0 2 * * *"   # Daily at 02:00 AM
./scripts/setup-cron.sh --show        # Inspect installed cron job
./scripts/setup-cron.sh --remove      # Remove cron job
```

---

## ☁️ Optional AWS Setup

Use the AWS CLI to provision a private, versioned S3 bucket, an SNS alert topic, and attach the least-privilege policy in [`iam/backup-iam-policy.json`](iam/backup-iam-policy.json):

```bash
# 1. Create private S3 bucket with versioning
aws s3api create-bucket --bucket <YOUR-BUCKET-NAME> --region us-east-2 \
  --create-bucket-configuration LocationConstraint=us-east-2

aws s3api put-public-access-block --bucket <YOUR-BUCKET-NAME> \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-versioning --bucket <YOUR-BUCKET-NAME> \
  --versioning-configuration Status=Enabled

# 2. Create SNS topic & subscribe email
aws sns create-topic --name automated-backup-alerts --region us-east-2
aws sns subscribe --topic-arn <YOUR-SNS-TOPIC-ARN> \
  --protocol email --notification-endpoint <YOUR-EMAIL> --region us-east-2
# Confirm the subscription link sent to your inbox

# 3. Run backup with off-site upload & email alerts
bash scripts/backup.sh \
  --source /var/www/app \
  --dest ./backups \
  --prefix prod \
  --s3-bucket <YOUR-BUCKET-NAME> \
  --sns-topic-arn <YOUR-SNS-TOPIC-ARN> \
  --region us-east-2
```

### Cost & Cleanup
After testing/demos, empty and delete the S3 bucket (including versions) and remove the SNS topic so ongoing AWS charges stay **$0**.

---

## 📁 Project Structure

```text
automated-backup-system/
├── .github/workflows/ci.yml       # GitHub Actions CI (Bash syntax + tests + Python tests)
├── config/
│   └── backup.conf.example        # Environment configuration template
├── docs/
│   └── INTERVIEW_GUIDE.md         # Resume bullets & technical interview Q&A
├── iam/
│   └── backup-iam-policy.json     # Least-privilege IAM policy (S3 + SNS)
├── screenshots/                   # 8 live execution & AWS Console screenshots
├── scripts/
│   ├── backup.sh                  # Standalone Bash backup engine (primary)
│   ├── restore.sh                 # Standalone Bash list, verify & safe restore
│   ├── setup-cron.sh              # Idempotent cron job installer
│   └── test-bash.sh               # End-to-end Bash test suite
├── src/                           # Optional Python CLI counterpart
├── tests/test_backup_manager.py   # Python unit tests (7/7 passing)
├── requirements.txt               # Optional Python dependencies (boto3, pytest)
└── README.md
```

---

## 🧹 CLI Reference (`backup.sh`)

| Flag | Default | Description |
|---|---|---|
| `-c, --config FILE` | `config/backup.conf` | Load environment config file |
| `-s, --source PATH` | *(required)* | File or directory to back up (repeatable) |
| `-d, --dest DIR` | `./backups` | Local backup destination directory |
| `-p, --prefix NAME` | `backup` | Archive filename prefix |
| `-r, --retention-days N` | `7` | Delete archives older than `N` days |
| `-k, --keep-last N` | `5` | Always preserve the newest `N` archives |
| `-e, --exclude PATTERNS` | `.git,__pycache__,node_modules,*.tmp,*.log` | Comma-separated exclude patterns |
| `--s3-bucket BUCKET` | *(off)* | Optional AWS S3 bucket for off-site upload |
| `--s3-prefix PREFIX` | `backups` | S3 key prefix |
| `--storage-class CLASS` | `STANDARD_IA` | S3 storage class |
| `--sns-topic-arn ARN` | *(off)* | Optional SNS topic ARN for alerts |
| `--region REGION` | `ap-south-1` | AWS region |
| `--log-file FILE` | `./logs/backup.log` | Log file path |
| `--dry-run` | `off` | Preview actions without modifying files |

---

## 🧪 CI Pipeline

Every push and pull request to `main` triggers [`.github/workflows/ci.yml`](.github/workflows/ci.yml):
1. Validates Bash syntax across all scripts (`bash -n`).
2. Runs the end-to-end Bash test suite (`scripts/test-bash.sh`).
3. Runs the optional Python unit test suite (`7/7` tests).

---

<div align="center">

Built by **[Pallavi Adbale](https://github.com/pallavi-adbale)** • See [`docs/INTERVIEW_GUIDE.md`](docs/INTERVIEW_GUIDE.md) for resume bullets & interview Q&A

</div>
