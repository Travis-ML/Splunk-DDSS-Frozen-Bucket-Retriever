# pull-splunk-frozen-buckets

A bash utility for selectively downloading frozen Splunk Cloud buckets from S3 (DDSS) based on a time window, so they can be thawed and searched again.

## Overview

When Splunk Cloud freezes buckets, they get pushed to S3 via Dynamic Data Self Storage (DDSS). If you need to search that data again, you have to pull those buckets back down and thaw them. This script handles the retrieval side of that process.

It lists all `db_*` frozen bucket folders under a given index prefix in S3, filters them by time overlap against your requested window, and copies only the matching buckets to a local staging directory. From there you can proceed with your normal thaw workflow.

The time overlap logic works by parsing the epoch timestamps embedded in the bucket folder names (`db_<most_recent_epoch>_<oldest_epoch>_<id>_<guid>`). A bucket is considered a match if its time range overlaps with your requested window at all.

## Requirements

- AWS CLI v2 installed and configured with valid credentials
- IAM permissions: `s3:ListBucket`, `s3:GetObject` (and `kms:Decrypt` if your DDSS bucket uses SSE-KMS)
- Bash 4+ (ships with most Linux distros; macOS users may need to `brew install bash`)

## Usage

```bash
BUCKET="your-s3-bucket" INDEX_PREFIX="your_index" ./pull_splunk_frozen_buckets.sh "<start_time>" "<end_time>"
```

Time formats accepted (UTC):

- Epoch seconds: `1748736000`
- ISO-ish datetime: `2025-06-01 00:00:00` or `2025-06-01T00:00:00`

### Dry Run (Recommended First)

Always start with a dry run to see what would be pulled without actually downloading anything:

```bash
BUCKET="my-splunk-frozen-bucket" \
INDEX_PREFIX="dhs_iis" \
DEST_ROOT="/splunkdata/thaw_staging" \
DRY_RUN=1 \
./pull_splunk_frozen_buckets.sh "2025-06-01 00:00:00" "2025-11-30 23:59:59"
```

### With a Base Prefix

Some DDSS configurations place an additional prefix before the index name in S3. If your bucket layout looks like `s3://bucket/splunkcloudfrozen/myindex/db_.../`, set `BASE_PREFIX`:

```bash
BUCKET="my-splunk-frozen-bucket" \
BASE_PREFIX="splunkcloudfrozen" \
INDEX_PREFIX="dhs_iis" \
DEST_ROOT="/splunkdata/thaw_staging" \
./pull_splunk_frozen_buckets.sh "2025-06-01 00:00:00" "2025-11-30 23:59:59"
```

### Parallel Downloads

For large restores, enable parallel copying to speed things up (at the cost of more network and disk I/O):

```bash
PARALLEL_COPY=1 PARALLEL_JOBS=8 \
BUCKET="my-bucket" INDEX_PREFIX="main" \
./pull_splunk_frozen_buckets.sh "2025-01-01 00:00:00" "2025-06-30 23:59:59"
```

## Configuration

All configuration is done through environment variables. Nothing needs to be edited in the script itself.

| Variable | Required | Default | Description |
|---|---|---|---|
| `BUCKET` | Yes | -- | S3 bucket name where DDSS frozen data lives |
| `INDEX_PREFIX` | Yes | -- | Splunk index name to pull buckets for |
| `BASE_PREFIX` | No | (empty) | Optional path prefix before the index name in S3 |
| `DEST_ROOT` | No | `./downloaded_frozen` | Local directory for downloaded buckets |
| `DRY_RUN` | No | `0` | Set to `1` to preview without downloading |
| `PRINT_MATCHES` | No | `1` | Set to `0` to suppress printing matched bucket names |
| `PARALLEL_COPY` | No | `0` | Set to `1` to download buckets in parallel |
| `PARALLEL_JOBS` | No | `4` | Number of parallel download workers |
| `MAX_KEYS` | No | `1000` | Page size for S3 listing calls |
| `AWS_BIN` | No | `aws` | Path to the AWS CLI binary |

## Output Layout

Downloaded buckets land in a directory structure that mirrors the S3 layout:

```
DEST_ROOT/
  <index>/
    db_<most_recent>_<oldest>_<id>_<guid>/
      ...bucket contents...
    db_<most_recent>_<oldest>_<id>_<guid>/
      ...bucket contents...
```

## After Downloading

Once the buckets are local, you will need to thaw them through your Splunk instance. The typical workflow involves copying or moving the downloaded `db_*` directories into your Splunk thawed directory (usually `$SPLUNK_HOME/var/lib/splunk/<index>/thaweddb/`) and then rebuilding the bucket manifests with `splunk rebuild`. Consult the Splunk documentation on restoring archived data for the full procedure specific to your deployment.

## License

MIT
