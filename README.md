# Plex Docker Diagnostics Tool

A comprehensive diagnostic script for troubleshooting Plex Media Server crashes and hangs when running in Docker.

## Quick Start

```bash
# Make the script executable
chmod +x plex_diagnostics.sh

# Run with default container name (plex)
./plex_diagnostics.sh

# Run with custom container name
PLEX_CONTAINER=YourContainerName ./plex_diagnostics.sh
```

## What It Does

This script automatically collects and analyzes:

- **Docker Information**: Container logs, stats, configuration, restart counts
- **System Logs**: Kernel messages, syslog, OOM killer activity
- **Plex Logs**: Recent Plex Media Server logs and crash reports
- **Resource Usage**: Memory, CPU, disk space, file descriptors
- **Common Issues**: 
  - Segmentation faults
  - Out of memory kills
  - Network mount problems
  - Hardware transcoding errors
  - Database corruption
  - Zombie processes

## Output

The script generates:
- **Screen Output**: Quick analysis with immediate issues highlighted
- **Archive File**: `plex_diagnostics_YYYYMMDD_HHMMSS.tar.gz` containing all collected data
- **File Size**: Typically 10-50MB depending on log sizes

## Requirements

- Docker installed and accessible
- Root access or user with docker privileges
- Linux-based host system

## How It Works

1. **Builds a diagnostic container** with all necessary tools (Alpine Linux based)
2. **Validates access** to the Plex container and required resources
3. **Collects data** using read-only commands (no modifications to your system)
4. **Analyzes logs** for common crash patterns
5. **Creates archive** with all findings for detailed analysis

## Common Issues It Detects

- **ffprobe crashes**: Media files causing segmentation faults
- **Memory exhaustion**: Container running out of memory
- **Network mount timeouts**: NFS/CIFS shares becoming unresponsive
- **Database locks**: SQLite database corruption or locks
- **File descriptor limits**: Too many open files
- **Hardware transcoding failures**: GPU/VAAPI/NVENC issues

## Privacy Note

The script collects:
- Container logs and configuration
- System logs mentioning Plex or Docker
- File listings (not file contents) from Plex directories

No media files or personal content is accessed.

## Troubleshooting

If the script fails:
1. Verify Docker is running: `docker ps`
2. Check your container name: `docker ps | grep -i plex`
3. Ensure you have proper permissions: `docker ps` should work
4. The container should be running (script will warn if it's stopped)

## Example Output

```
=== Plex Docker Diagnostics Tool ===
Building diagnostic container...
Running diagnostics in container...
Target container: Plex-Media-Server

[... validation checks ...]

📊 Quick Analysis:
✓ No OOM killer activity detected
⚠️ FOUND: Segmentation faults detected!
Container restart count: 5 (Exit code: 137, OOM Killed: true)
Container state: running (Health: healthy)

📦 Full diagnostics saved to: plex_diagnostics_20250907_225332.tar.gz
File size: 12.3M
```