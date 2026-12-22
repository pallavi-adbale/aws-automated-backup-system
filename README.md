<div align="center">

# Automated Linux Backup System (Bash + AWS)

**Automated server backup and disaster recovery pipeline built with Bash scripting, Amazon S3, least-privilege IAM, and SNS email alerting.**

[![Bash](https://img.shields.io/badge/Bash-5.1+-4EAA25?style=for-the-badge&logo=gnubash&logoColor=white)](scripts/backup.sh)
[![AWS S3](https://img.shields.io/badge/AWS-S3-569A31?style=for-the-badge&logo=amazons3&logoColor=white)](#aws-setup-used)
[![AWS IAM](https://img.shields.io/badge/AWS-IAM-DD344C?style=for-the-badge&logo=amazoniam&logoColor=white)](iam/backup-iam-policy.json)
[![AWS SNS](https://img.shields.io/badge/AWS-SNS-FF4F8B?style=for-the-badge&logo=amazonsns&logoColor=white)](#aws-setup-used)
[![CI](https://img.shields.io/badge/GitHub_Actions-CI-2088FF?style=for-the-badge&logo=githubactions&logoColor=white)](.github/workflows/ci.yml)

[Architecture](#-architecture) • [What Was Built](#-what-was-built) • [Screenshots](#-screenshots) • [How to Run](#-how-to-run) • [AWS Setup](#-aws-setup-used)

</div>

---

## Architecture

```mermaid
flowchart TB
    subgraph HOST["WSL Linux Host"]
        DATA[("Source Files<br/>(app.conf, db_dump.sql)")]
    end

    subgraph ENGINE["Backup Script (scripts/backup.sh)"]
        direction LR
        LOCK["Atomic Lock<br/>(mkdir lockfile)"]
        TAR["Compress<br/>(tar -czf + excludes)"]
        HASH["Integrity Proof<br/>(.sha256 + manifest.json)"]
        RET["Retention Pruning<br/>(Days + Keep-Last)"]
        LOCK --> TAR --> HASH --> RET
    end

    subgraph AWS["AWS Cloud (us-east-2)"]
        direction LR
        IAM["IAM Policy<br/>(Least Privilege)"]
        S3[("S3 Bucket<br/>(pallavi-backup-demo-2026<br/>AES256 + Standard-IA)")]
        SNS["SNS Topic<br/>(automated-backup-alerts)"]
        MAIL["Gmail Alert<br/>([BACKUP SUCCESS])"]
        SNS --> MAIL
    end

    subgraph DR["Restore & Verification (scripts/restore.sh)"]
        direction LR
        LIST["List Backups"]
        VERIFY["SHA-256 Check<br/>(Blocks Tampered Files)"]
        RESTORE["Safe Restore<br/>(Blocks ../ Paths)"]
        LIST --> VERIFY --> RESTORE
    end

    DATA --> LOCK
    HASH -->|"aws s3 cp"| S3
    HASH -->|"Success / ERR Trap"| SNS
    IAM -.->|"Scoped Access"| S3
    IAM -.->|"sns:Publish"| SNS
    RET -.->|"Local Archive"| LIST
    S3 -.->|"Off-site Copy"| VERIFY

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

## What Was Built

| Component | File / Service | What It Does |
|---|---|---|
| **Backup Engine** | [`scripts/backup.sh`](scripts/backup.sh) | Uses `set -Eeuo pipefail`, atomic `mkdir` lockfile, `EXIT`/`ERR` traps, `tar -czf` with excludes, `.sha256` + `.manifest.json`, retention pruning, dry-run mode, S3 upload, and SNS alerts |
| **Restore & Verify** | [`scripts/restore.sh`](scripts/restore.sh) | Lists backups, verifies SHA-256 integrity, blocks corrupted/tampered archives, and rejects unsafe `../` or `/` tar paths before extracting |
| **End-to-End Tests** | [`scripts/test-bash.sh`](scripts/test-bash.sh) | Verifies dry-run, archive + checksum + excludes, restore roundtrip, tamper detection, and retention policy (`5/5 PASS`) |
| **IAM Policy** | [`iam/backup-iam-policy.json`](iam/backup-iam-policy.json) | Customer-managed least-privilege policy scoped only to the backup S3 bucket (`backups/*`) and the single SNS topic ARN |
| **Amazon S3** | `us-east-2` | Private bucket with Object Ownership (`Bucket owner enforced`), disabled public ACLs, AES-256 encryption, and `.tar.gz` uploaded to `Standard-IA` |
| **Amazon SNS** | `us-east-2` | Topic `automated-backup-alerts` with confirmed email subscription delivering real `[BACKUP SUCCESS]` notifications |

---

## Screenshots

### Automated Tests & Live Backup Execution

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

## How to Run

### 1. Run End-to-End Bash Tests
```bash
bash -n scripts/backup.sh scripts/restore.sh scripts/test-bash.sh
bash scripts/test-bash.sh
```

### 2. Run Backup (with S3 Upload & SNS Alert)
```bash
bash scripts/backup.sh \
  --source ./demo_data \
  --dest ./backups \
  --prefix prod \
  --s3-bucket <YOUR-BUCKET-NAME> \
  --sns-topic-arn <YOUR-SNS-TOPIC-ARN> \
  --region us-east-2
```

This creates 3 files locally and uploads all 3 to `s3://<YOUR-BUCKET-NAME>/backups/`:
- `prod_YYYYMMDD_HHMMSS.tar.gz` (compressed archive, `AES256`, `STANDARD_IA`)
- `prod_YYYYMMDD_HHMMSS.tar.gz.sha256` (SHA-256 checksum)
- `prod_YYYYMMDD_HHMMSS.manifest.json` (metadata: size, file count, sources, timestamp)

### 3. List, Verify & Restore
```bash
bash scripts/restore.sh list ./backups
bash scripts/restore.sh verify ./backups/<archive>.tar.gz
bash scripts/restore.sh restore ./backups/<archive>.tar.gz ./restored
```

---

## AWS Setup Used

1. **S3 Bucket (`us-east-2`)**: Created private bucket with Block Public Access enabled, Versioning enabled, Object Ownership set to `Bucket owner enforced`, and SSE-S3 encryption.
2. **SNS Topic (`us-east-2`)**: Created `automated-backup-alerts` standard topic and confirmed the email subscription.
3. **IAM Policy**: Created customer-managed policy `automated-backup-least-privilege-policy` from [`iam/backup-iam-policy.json`](iam/backup-iam-policy.json) (replace placeholders with your bucket name, region, and account ID).
4. **Cleanup**: Empty and delete the S3 bucket (including versions) and delete the SNS topic after demos to keep costs at **$0**.

---

## Project Structure

```text
aws-automated-backup-system/
├── .github/workflows/ci.yml       # GitHub Actions CI
├── iam/
│   └── backup-iam-policy.json     # Least-privilege IAM policy (S3 + SNS)
├── screenshots/                   # 8 live execution & AWS Console screenshots
├── scripts/
│   ├── backup.sh                  # Standalone Bash backup engine
│   ├── restore.sh                 # Standalone Bash list, verify & safe restore
│   └── test-bash.sh               # End-to-end Bash test suite
└── README.md
```

---

<div align="center">

Built by **[Pallavi Adbale](https://github.com/pallavi-adbale)**

</div>
