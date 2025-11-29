# JFrog Artifactory Repository Migrator

A bash script that migrates JFrog Artifactory repositories from one instance to another. Because manually copying repo configs is for peasants.

## What It Does

This tool migrates all your Artifactory repository configurations (LOCAL, REMOTE, FEDERATED, DISTRIBUTION, VIRTUAL) from a source instance to a destination instance. It handles the migration intelligently:

- **Topological sorting** - Creates repos in the right order (LOCAL → REMOTE → FEDERATED → DISTRIBUTION → VIRTUAL) so you don't get dependency errors
- **Password detection** - Warns you when repos have password fields that need manual updates
- **Retry logic** - Network hiccups? No problem. Exponential backoff handles transient failures
- **Selective filtering** - Skip system repos and custom prefixes you don't want to migrate
- **Pretty colors** - Because terminal output should look good (colorized logging)

## Quick Start

### What You Need

- `bash` 4.0+ (obviously)
- `curl` (for API calls)
- `jq` (for JSON parsing - install it if you don't have it)
- `base64` (usually pre-installed)

### Setup

1. Clone this thing:
```bash
git clone <your-repo-url>
cd <repo-name>
```

2. Make the script executable (Linux/Mac/Git Bash):
```bash
chmod +x mig.sh
```

On Windows, you'll need Git Bash or WSL to run it anyway.

## Usage

Run the migration script:

```bash
./mig.sh
```


### Configuration

Set these environment variables before running (don't commit them, obviously):

```bash
export SOURCE_URL="http://source-artifactory:8082"
export SOURCE_USER="admin"
export SOURCE_PASSWORD="your-password"
export DESTINATION_URL="http://dest-artifactory:8082"
export DESTINATION_USER="admin"
export DESTINATION_PASSWORD="your-password"
```

Optional tweaks:

```bash
export REQUEST_DELAY_SECONDS=0.2    # Throttle requests (default: 0.2)
export CONNECT_TIMEOUT=10            # Connection timeout (default: 10)
export REQUEST_RETRIES=3             # Retry attempts (default: 3)
```

## How It Works

The script connects to your source Artifactory instance via REST API, fetches all repository configurations, validates them, and then creates them on the destination instance in the correct dependency order. It handles errors gracefully and provides clear feedback about what's happening.

## Customization

To customize which repositories are skipped, edit the `should_skip_repository()` function in `mig.sh`:

- **System repositories**: Currently hardcoded to skip `jcenter` and `example-repo-local` (line 159)
- **Custom prefixes**: For LOCAL repositories, add your custom prefixes to the `blocked_keywords` array (line 164). For example:
  ```bash
  local blocked_keywords=("test-" "temp-" "backup-")
  ```

## License

MIT - Do whatever you want with it. See [LICENSE](./LICENSE) for the legal stuff.
