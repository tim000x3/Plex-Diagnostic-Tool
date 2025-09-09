#!/bin/bash

# Plex Docker Diagnostics Script
# This script collects diagnostic information about Plex crashes/hangs

# Check if we're running inside the diagnostic container
if [ -f /.dockerenv ] && [ "$INSIDE_DIAGNOSTIC_CONTAINER" = "true" ]; then
    # We're inside the container, proceed with diagnostics
    echo "=== Running diagnostics from inside container ==="
else
    # We're on the host, build and run ourselves in a container
    echo "=== Plex Docker Diagnostics Tool ==="
    
    # Check if docker is available
    if ! command -v docker &> /dev/null; then
        echo "ERROR: Docker is required but not found!"
        exit 1
    fi
    
    echo "Building diagnostic container..."
    
    # Create a temporary Dockerfile
    TEMP_DOCKERFILE="/tmp/Dockerfile.plex-diagnostics.$$"
    cat > "$TEMP_DOCKERFILE" << 'DOCKERFILE_END'
FROM alpine:latest
RUN apk add --no-cache \
    bash docker-cli grep gawk coreutils procps \
    util-linux bc strace net-tools iproute2 findutils \
    tar gzip curl jq
WORKDIR /diagnostics
DOCKERFILE_END

    # Build the container
    docker build -t plex-diagnostics:latest -f "$TEMP_DOCKERFILE" /tmp/ > /dev/null 2>&1
    if [ $? -ne 0 ]; then
        echo "Failed to build diagnostic container. Trying with output..."
        docker build -t plex-diagnostics:latest -f "$TEMP_DOCKERFILE" /tmp/
    fi
    rm -f "$TEMP_DOCKERFILE"
    
    echo "Running diagnostics in container..."
    
    # Run this script inside the container with all necessary mounts
    # Need --privileged to read kernel logs (dmesg) for crash detection
    docker run --rm --privileged \
        -e INSIDE_DIAGNOSTIC_CONTAINER=true \
        -e PLEX_CONTAINER="${PLEX_CONTAINER:-plex}" \
        -v /var/run/docker.sock:/var/run/docker.sock:ro \
        -v /var/log:/hostlogs:ro \
        -v /proc:/hostproc:ro \
        -v "$(pwd)":/output \
        -v "$(realpath $0)":/diagnostics/script.sh:ro \
        -w /output \
        plex-diagnostics:latest bash /diagnostics/script.sh
    
    # Exit with the container's exit code
    exit $?
fi

# ===== EVERYTHING BELOW HERE RUNS INSIDE THE CONTAINER =====

# Configuration
CONTAINER_NAME="${PLEX_CONTAINER:-plex}"  # Default to 'plex' if not set
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_DIR="./plex_diagnostics_${TIMESTAMP}"
ARCHIVE_NAME="plex_diagnostics_${TIMESTAMP}.tar.gz"

echo "Target container: $CONTAINER_NAME"
echo ""

# === VALIDATION: Check everything we need BEFORE starting ===
echo "=== Validating Access ==="
VALIDATION_FAILED=0

# Check if container exists
echo -n "Checking container exists... "
if ! docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    echo "FAILED"
    echo "ERROR: Container '$CONTAINER_NAME' not found!"
    echo "Available containers:"
    docker ps -a --format 'table {{.Names}}\t{{.Status}}'
    exit 1
fi
echo "OK"

# Check if container is running
echo -n "Checking container is running... "
if [ "$(docker inspect $CONTAINER_NAME --format='{{.State.Status}}')" != "running" ]; then
    echo "WARNING - Container is not running (status: $(docker inspect $CONTAINER_NAME --format='{{.State.Status}}'))"
    echo "  Some diagnostics may fail"
else
    echo "OK"
fi

# Check Docker socket access
echo -n "Checking Docker access... "
if ! docker version > /dev/null 2>&1; then
    echo "FAILED"
    echo "ERROR: Cannot access Docker socket!"
    exit 1
fi
echo "OK"

# Check Plex logs are accessible
echo -n "Checking Plex logs access... "
PLEX_LOGS_DIR=""
for path in "/config/Library/Application Support/Plex Media Server/Logs" \
            "/config/Logs" \
            "/data/Library/Application Support/Plex Media Server/Logs" \
            "/config/Plex Media Server/Logs" \
            "/app/plex/Library/Application Support/Plex Media Server/Logs"; do
    # Just check if directory exists - docker cp will handle permissions
    if docker exec $CONTAINER_NAME test -d "$path" 2>/dev/null; then
        PLEX_LOGS_DIR="$path"
        break
    fi
done

if [ -z "$PLEX_LOGS_DIR" ]; then
    echo "WARNING"
    echo "  Could not find Plex logs directory - will continue without Plex logs"
else
    # Try to count logs - this might fail due to permissions but that's OK
    # We'll still try to copy them with docker cp which has elevated privileges
    LOG_COUNT=$(docker exec $CONTAINER_NAME find "$PLEX_LOGS_DIR" -name "*.log" 2>/dev/null | wc -l)
    if [ "$LOG_COUNT" -eq 0 ]; then
        echo "OK (found directory at $PLEX_LOGS_DIR)"
    else
        echo "OK ($LOG_COUNT log files found at $PLEX_LOGS_DIR)"
    fi
fi

# Comprehensive pre-flight checks
echo ""
echo "=== Pre-flight Verification ==="

# Track what's available
HAVE_DMESG=false
HAVE_HOST_LOGS=false
HAVE_GPU=false
HAVE_NETSTAT=false
HAVE_MOUNTS=false

# First verify our diagnostic container has required tools
echo -n "Checking diagnostic container tools... "
MISSING_TOOLS=""
for tool in docker grep awk tar gzip; do
    if ! which $tool >/dev/null 2>&1; then
        MISSING_TOOLS="$MISSING_TOOLS $tool"
    fi
done
if [ -n "$MISSING_TOOLS" ]; then
    echo "FAILED"
    echo "ERROR: Missing critical tools in diagnostic container:$MISSING_TOOLS"
    echo "Container build may have failed. Exiting."
    exit 1
else
    echo "OK"
fi

# Check dmesg access (should work since we're running with --privileged)
echo -n "Checking kernel log access (dmesg)... "
if dmesg | head -1 >/dev/null 2>&1; then
    echo "OK"
    HAVE_DMESG=true
else
    echo "FAILED"
    echo "ERROR: Cannot access kernel logs despite --privileged flag"
    echo "This is critical for crash detection. Exiting."
    rm -rf "$OUTPUT_DIR" 2>/dev/null
    exit 1
fi

# Check host logs access
echo -n "Checking host logs access... "
if [ -d "/hostlogs" ]; then
    if [ -r "/hostlogs/syslog" ] || [ -r "/hostlogs/messages" ]; then
        echo "OK"
        HAVE_HOST_LOGS=true
    else
        echo "WARNING - Directory mounted but no readable logs"
    fi
else
    echo "WARNING - Host logs not mounted (mount with -v /var/log:/hostlogs:ro)"
fi

# Check container exec
echo -n "Checking container exec access... "
if docker exec $CONTAINER_NAME echo "test" >/dev/null 2>&1; then
    echo "OK"
else
    echo "FAILED - Cannot exec into container '$CONTAINER_NAME'"
    echo "Verify container is running: docker ps | grep $CONTAINER_NAME"
    exit 1
fi

# Verify network tools actually installed
echo -n "Checking network tools... "
if which netstat >/dev/null 2>&1 || which ss >/dev/null 2>&1; then
    echo "OK ($(which netstat >/dev/null 2>&1 && echo -n 'netstat '; which ss >/dev/null 2>&1 && echo -n 'ss'))"
    HAVE_NETSTAT=true
else
    echo "FAILED"
    echo "ERROR: Network tools not found in diagnostic container"
    echo "This indicates a build problem. Exiting."
    rm -rf "$OUTPUT_DIR" 2>/dev/null
    exit 1
fi

# Check GPU device access
echo -n "Checking GPU device access... "
if docker exec $CONTAINER_NAME ls /dev/dri >/dev/null 2>&1; then
    echo "OK"
    HAVE_GPU=true
else
    echo "Not found (normal if no GPU transcoding)"
fi

# Check mount detection
echo -n "Checking mount detection... "
if docker exec $CONTAINER_NAME mount >/dev/null 2>&1; then
    MOUNT_COUNT=$(docker exec $CONTAINER_NAME mount | grep -E 'nfs|cifs|smb' | wc -l)
    if [ "$MOUNT_COUNT" -gt 0 ]; then
        echo "OK ($MOUNT_COUNT network mounts found)"
        HAVE_MOUNTS=true
    else
        echo "OK (no network mounts)"
    fi
else
    echo "WARNING - Cannot check mounts"
fi

echo ""
echo "=== Starting Diagnostics ==="
echo "Working directory: $(pwd)"
echo "Output directory: $OUTPUT_DIR"
echo ""

# Create output directory in current location
mkdir -p "$OUTPUT_DIR"

# Function to save output
save_output() {
    local filename=$1
    local command=$2
    echo "Collecting: $filename..."
    eval "$command" > "$OUTPUT_DIR/$filename" 2>&1
}

echo "=== Collecting Docker Information ==="

# Docker container info
save_output "docker_inspect.json" "docker inspect $CONTAINER_NAME"
save_output "docker_stats.txt" "docker stats $CONTAINER_NAME --no-stream"
save_output "docker_logs_tail.txt" "docker logs $CONTAINER_NAME --tail 1000 2>&1"
save_output "docker_ps.txt" "docker ps -a --filter name=$CONTAINER_NAME --no-trunc"
save_output "docker_top.txt" "docker top $CONTAINER_NAME"
save_output "docker_events.txt" "docker events --since 48h --until now --filter container=$CONTAINER_NAME 2>/dev/null | tail -500"

# Get container's cgroup info for resource limits
# Check cgroup version and get memory/cpu stats
if [ -d "/sys/fs/cgroup/memory" ]; then
    # cgroup v1
    save_output "cgroup_memory.txt" "cat /sys/fs/cgroup/memory/docker/*/memory.* 2>/dev/null | head -100"
    save_output "cgroup_cpu.txt" "cat /sys/fs/cgroup/cpu/docker/*/cpu.* 2>/dev/null | head -100"
else
    # cgroup v2 (unified hierarchy)
    save_output "cgroup_memory.txt" "find /sys/fs/cgroup -name 'memory.*' -type f 2>/dev/null | xargs cat 2>/dev/null | head -100"
    save_output "cgroup_cpu.txt" "find /sys/fs/cgroup -name 'cpu.*' -type f 2>/dev/null | xargs cat 2>/dev/null | head -100"
fi

echo ""
echo "=== Collecting System Logs ==="

# System logs (last 48 hours)
# When running in container, logs are mounted at /hostlogs
if [ -d "/hostlogs" ]; then
    save_output "syslog_plex.txt" "grep -i 'plex\|docker\|oom\|killed\|error\|fail\|crash\|abort\|segfault' /hostlogs/syslog 2>/dev/null | tail -2000"
    save_output "kern_log.txt" "grep -i 'killed\|oom\|memory\|hung\|blocked\|uninterruptible' /hostlogs/kern.log 2>/dev/null | tail -1000"
    save_output "messages_log.txt" "grep -i 'plex\|docker\|error\|fail' /hostlogs/messages 2>/dev/null | tail -1000"
else
    # Fallback to regular paths if not in container
    save_output "syslog_plex.txt" "grep -i 'plex\|docker\|oom\|killed\|error\|fail\|crash\|abort\|segfault' /var/log/syslog 2>/dev/null | tail -2000"
    save_output "kern_log.txt" "grep -i 'killed\|oom\|memory\|hung\|blocked\|uninterruptible' /var/log/kern.log 2>/dev/null | tail -1000"
    save_output "messages_log.txt" "grep -i 'plex\|docker\|error\|fail' /var/log/messages 2>/dev/null | tail -1000"
fi

# Check dmesg (from host /proc if mounted)
if [ -f "/hostproc/kmsg" ]; then
    save_output "dmesg.txt" "dmesg | tail -5000"
else
    save_output "dmesg.txt" "dmesg -T | tail -5000"
fi

# Check for OOM killer activity
save_output "oom_check.txt" "dmesg -T | grep -i 'killed process\|oom-killer\|out of memory\|invoked oom' | tail -200"

# Check all available system logs for crashes
if [ -d "/hostlogs" ]; then
    save_output "all_crashes.txt" "find /hostlogs -type f -name '*.log' -exec grep -l 'segfault\|core dumped\|panic\|fatal error' {} \; 2>/dev/null"
else
    save_output "all_crashes.txt" "find /var/log -type f -name '*.log' -exec grep -l 'segfault\|core dumped\|panic\|fatal error' {} \; 2>/dev/null"
fi

# Get process limits
save_output "proc_limits.txt" "docker exec $CONTAINER_NAME cat /proc/1/limits 2>/dev/null"

# Check for file descriptor exhaustion
save_output "fd_count.txt" "docker exec $CONTAINER_NAME sh -c 'ls /proc/*/fd 2>/dev/null | wc -l' 2>/dev/null"

# Check network connections
# Check network connections
# Since we can't run netstat inside the Plex container, get raw network data
save_output "netstat.txt" "docker exec $CONTAINER_NAME sh -c 'echo \"Active Internet connections (TCP and UDP)\"; echo \"Proto Local Address           Foreign Address         State\"; cat /proc/net/tcp 2>/dev/null | tail -n +2 | head -20; cat /proc/net/udp 2>/dev/null | tail -n +2 | head -20' || echo 'Unable to get network info'"

echo ""
echo "=== Checking GPU/Hardware Transcoding ==="

# GPU and hardware transcoding checks (MAJOR crash cause)
if [ "$HAVE_GPU" = "true" ]; then
    save_output "gpu_devices.txt" "docker exec $CONTAINER_NAME ls -la /dev/dri 2>/dev/null"
    save_output "nvidia_smi.txt" "docker exec $CONTAINER_NAME nvidia-smi 2>/dev/null || echo 'No NVIDIA GPU'"
else
    echo "No GPU devices" > "$OUTPUT_DIR/gpu_devices.txt"
    echo "No NVIDIA GPU" > "$OUTPUT_DIR/nvidia_smi.txt"
fi

save_output "gpu_errors.txt" "dmesg | grep -i 'i915\|nvidia\|nouveau\|amdgpu\|vaapi\|vdpau\|nvenc\|qsv' | tail -100"

echo ""
echo "=== Checking Network Mounts ==="

# Network mount checks (SECOND most common crash cause)
save_output "mount_status.txt" "docker exec $CONTAINER_NAME mount | grep -E 'nfs|cifs|smb'"
save_output "mount_hang_test.txt" "docker exec $CONTAINER_NAME sh -c 'for mp in \$(mount | grep -E \"nfs|cifs|smb\" | cut -d\" \" -f3 | head -5); do ls \$mp 2>&1 | head -2; done' 2>/dev/null"
save_output "mount_errors.txt" "dmesg | grep -i 'nfs.*not responding\|cifs.*error\|smb.*timeout' | tail -50"

echo ""
echo "=== Checking Docker Daemon ==="

# Docker daemon issues (check host logs since we're in container)
if [ -d "/hostlogs" ]; then
    save_output "docker_daemon_errors.txt" "grep -i 'docker.*error.*$CONTAINER_NAME\|docker.*fail.*$CONTAINER_NAME' /hostlogs/syslog /hostlogs/daemon.log 2>/dev/null | tail -100"
else
    save_output "docker_daemon_errors.txt" "journalctl -u docker --since '48 hours ago' 2>/dev/null | grep -i 'error\|fail' | grep -i '$CONTAINER_NAME' | tail -100"
fi

echo ""
echo "=== Checking Disk Space ==="

# Check transcode directory space (common crash cause)
save_output "transcode_space.txt" "docker exec $CONTAINER_NAME df -h /transcode /tmp /dev/shm /config 2>/dev/null"
save_output "database_sizes.txt" "docker exec $CONTAINER_NAME sh -c 'DB_DIR=\"/config/Library/Application Support/Plex Media Server/Plug-in Support/Databases\"; if [ -d \"\$DB_DIR\" ]; then ls -lah \"\$DB_DIR\"/*.db* 2>/dev/null; else find /config -maxdepth 5 -name \"*.db\" -exec ls -lah {} \\; 2>/dev/null; fi' | head -20"

echo ""
echo "=== Collecting Plex Logs ==="

# Use the PLEX_LOGS_DIR we already found during validation
if [ -z "$PLEX_LOGS_DIR" ]; then
    echo "Skipping Plex logs (directory not found during validation)"
    echo "Could not find Plex logs directory" > "$OUTPUT_DIR/plex_logs_error.txt"
else
    echo "Attempting to copy Plex logs from: $PLEX_LOGS_DIR"
    # Copy Plex logs from container to temp dir, then tar them
    TEMP_LOG_DIR="/tmp/plex_logs_$$"
    COPY_ERROR="/tmp/copy_error_$$"
    
    # Try to copy with error capture
    if docker cp "$CONTAINER_NAME:$PLEX_LOGS_DIR/." "$TEMP_LOG_DIR" 2>"$COPY_ERROR"; then
        if [ -d "$TEMP_LOG_DIR" ] && [ "$(ls -A "$TEMP_LOG_DIR" 2>/dev/null)" ]; then
            # Get absolute path for OUTPUT_DIR before changing directory
            ABS_OUTPUT_DIR="$(cd "$(dirname "$OUTPUT_DIR")" && pwd)/$(basename "$OUTPUT_DIR")"
            cd "$TEMP_LOG_DIR" && tar czf "$ABS_OUTPUT_DIR/plex_logs.tar.gz" *.log 2>/dev/null
            cd - > /dev/null
            echo "Successfully collected Plex logs"
        else
            echo "WARNING: Directory copied but appears empty"
        fi
        rm -rf "$TEMP_LOG_DIR"
    else
        echo "WARNING: Failed to copy Plex logs from $PLEX_LOGS_DIR"
        echo "Error: $(cat "$COPY_ERROR" 2>/dev/null | head -1)"
        echo "Failed to copy Plex logs from $PLEX_LOGS_DIR" > "$OUTPUT_DIR/plex_logs_error.txt"
    fi
    
    rm -f "$COPY_ERROR"
    
    if [ ! -s "$OUTPUT_DIR/plex_logs.tar.gz" ]; then
        echo "Unable to collect Plex logs" > "$OUTPUT_DIR/plex_logs_error.txt"
    fi
fi

# Get Plex crash reports
echo "Checking for Plex crash reports..."
CRASH_DIR="/config/Library/Application Support/Plex Media Server/Crash Reports"
if docker exec $CONTAINER_NAME test -d "$CRASH_DIR" 2>/dev/null; then
    TEMP_CRASH_DIR="/tmp/plex_crash_$$"
    docker cp "$CONTAINER_NAME:$CRASH_DIR" "$TEMP_CRASH_DIR" 2>/dev/null
    if [ -d "$TEMP_CRASH_DIR" ]; then
        tar czf "$OUTPUT_DIR/plex_crash_reports.tar.gz" -C "/tmp" "$(basename "$TEMP_CRASH_DIR")" 2>/dev/null
        rm -rf "$TEMP_CRASH_DIR"
    fi
fi

# Also check for system crash dumps and core files (only in likely locations)
echo "Checking for system crash dumps..."
docker exec $CONTAINER_NAME find /config /tmp /var/crash /var/core -maxdepth 3 \( -name "core.*" -o -name "*.dmp" -o -name "*.crash" \) 2>/dev/null | head -20 > "$OUTPUT_DIR/crash_files.txt" || true

# Check IPv6 issues (causes hangs)
save_output "ipv6_disabled.txt" "docker exec $CONTAINER_NAME cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null"

# Check for active library scan
save_output "active_scan.txt" "docker exec $CONTAINER_NAME sh -c 'ps aux 2>/dev/null | grep \"Plex Media Scanner\" | grep -v grep' 2>/dev/null"

echo ""
echo "=== Analyzing for Common Issues ==="

# Analysis results file
ANALYSIS_FILE="$OUTPUT_DIR/analysis_results.txt"
echo "=== Plex Diagnostics Analysis ===" > "$ANALYSIS_FILE"
echo "Timestamp: $(date)" >> "$ANALYSIS_FILE"
echo "Container: $CONTAINER_NAME" >> "$ANALYSIS_FILE"
echo "" >> "$ANALYSIS_FILE"

# Track if we found issues
ISSUES_FOUND=0

# Check for OOM kills
echo "Checking for OOM kills..." 
if dmesg | grep -q -i "killed process.*plex\|oom-killer.*plex\|out of memory"; then
    echo "⚠️  FOUND: Out of Memory killer activity detected!" | tee -a "$ANALYSIS_FILE"
    dmesg -T | grep -i "killed process\|oom-killer\|out of memory" | tail -10 >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
else
    echo "✓ No OOM killer activity detected" | tee -a "$ANALYSIS_FILE"
fi

# Check for segmentation faults
echo "Checking for segmentation faults..."
if dmesg | grep -q -i "segfault\|sigsegv\|general protection"; then
    echo "⚠️  FOUND: Segmentation faults detected!" | tee -a "$ANALYSIS_FILE"
    dmesg -T | grep -i "segfault\|sigsegv\|general protection" | tail -10 >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check for kernel panics or oops
echo "Checking for kernel issues..."
if dmesg | grep -q -i "kernel panic\|oops\|bug:"; then
    echo "⚠️  FOUND: Kernel issues detected!" | tee -a "$ANALYSIS_FILE"
    dmesg -T | grep -i "kernel panic\|oops\|bug:" | tail -10 >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check for IO errors
echo "Checking for IO/disk errors..."
if dmesg | grep -q -i "i/o error\|read error\|write error\|ata.*error\|ext4.*error"; then
    echo "⚠️  FOUND: Disk/IO errors detected!" | tee -a "$ANALYSIS_FILE"
    dmesg -T | grep -i "i/o error\|read error\|write error\|ata.*error" | tail -10 >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check for hardware transcoding issues (MAJOR crash cause)
echo "Checking for hardware transcoding issues..."
if docker logs $CONTAINER_NAME --tail 5000 2>&1 | grep -q -i "transcode.*error\|hwaccel.*fail\|vaapi\|nvenc\|qsv.*error"; then
    echo "⚠️  FOUND: Hardware transcoding errors detected!" | tee -a "$ANALYSIS_FILE"
    docker logs $CONTAINER_NAME --tail 5000 2>&1 | grep -i "transcode.*error\|hwaccel.*fail" | tail -10 >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check for network mount issues (SECOND most common crash cause)
echo "Checking for network mount issues..."
if [ -f "$OUTPUT_DIR/mount_errors.txt" ] && [ -s "$OUTPUT_DIR/mount_errors.txt" ]; then
    echo "⚠️  FOUND: Network mount errors detected!" | tee -a "$ANALYSIS_FILE"
    head -10 "$OUTPUT_DIR/mount_errors.txt" >> "$ANALYSIS_FILE"
    echo "" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check if mount hang test failed
if grep -q "Timeout" "$OUTPUT_DIR/mount_hang_test.txt" 2>/dev/null; then
    echo "⚠️  FOUND: Network mounts appear to be hanging!" | tee -a "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check container restart count and exit codes
RESTART_COUNT=$(docker inspect $CONTAINER_NAME --format='{{.RestartCount}}' 2>/dev/null)
EXIT_CODE=$(docker inspect $CONTAINER_NAME --format='{{.State.ExitCode}}' 2>/dev/null)
OOM_KILLED=$(docker inspect $CONTAINER_NAME --format='{{.State.OOMKilled}}' 2>/dev/null)
echo "Container restart count: $RESTART_COUNT (Exit code: $EXIT_CODE, OOM Killed: $OOM_KILLED)" | tee -a "$ANALYSIS_FILE"

if [ "$OOM_KILLED" = "true" ]; then
    echo "⚠️  Container was OOM killed!" | tee -a "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

if [ "$EXIT_CODE" != "0" ] && [ "$EXIT_CODE" != "" ]; then
    echo "⚠️  Container exited with non-zero code: $EXIT_CODE" | tee -a "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check container state
CONTAINER_STATE=$(docker inspect $CONTAINER_NAME --format='{{.State.Status}}')
CONTAINER_HEALTH=$(docker inspect $CONTAINER_NAME --format='{{.State.Health.Status}}' 2>/dev/null || echo "N/A")
echo "Container state: $CONTAINER_STATE (Health: $CONTAINER_HEALTH)" | tee -a "$ANALYSIS_FILE"

# Check memory limits and usage
MEM_LIMIT=$(docker inspect $CONTAINER_NAME --format='{{.HostConfig.Memory}}')
if [ "$MEM_LIMIT" = "0" ]; then
    echo "⚠️  No memory limit set on container" | tee -a "$ANALYSIS_FILE"
else
    echo "Memory limit: $((MEM_LIMIT / 1024 / 1024)) MB" | tee -a "$ANALYSIS_FILE"
fi

# Check CPU limits
CPU_LIMIT=$(docker inspect $CONTAINER_NAME --format='{{.HostConfig.CpuShares}}')
CPU_QUOTA=$(docker inspect $CONTAINER_NAME --format='{{.HostConfig.CpuQuota}}')
echo "CPU Shares: $CPU_LIMIT, CPU Quota: $CPU_QUOTA" >> "$ANALYSIS_FILE"

# Check for ulimit issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Container Ulimits ===" >> "$ANALYSIS_FILE"
if command -v python3 &> /dev/null; then
    docker inspect $CONTAINER_NAME --format='{{json .HostConfig.Ulimits}}' | python3 -m json.tool >> "$ANALYSIS_FILE" 2>/dev/null
elif command -v python &> /dev/null; then
    docker inspect $CONTAINER_NAME --format='{{json .HostConfig.Ulimits}}' | python -m json.tool >> "$ANALYSIS_FILE" 2>/dev/null
else
    docker inspect $CONTAINER_NAME --format='{{json .HostConfig.Ulimits}}' >> "$ANALYSIS_FILE" 2>/dev/null
fi

# Check for recent errors in docker logs (expanded patterns)
echo "" >> "$ANALYSIS_FILE"
echo "=== Recent Error Patterns in Docker Logs ===" >> "$ANALYSIS_FILE"
ERROR_PATTERNS="error\|fatal\|panic\|crash\|failed\|cannot\|unable\|exception\|traceback\|abort\|core dump\|segfault\|violation\|corrupted\|bad file\|broken pipe\|connection reset\|timeout\|refused\|denied\|insufficient\|exceeded\|deadlock\|hung\|freeze\|unresponsive"
docker logs $CONTAINER_NAME --tail 1000 2>&1 | grep -i "$ERROR_PATTERNS" | tail -50 >> "$ANALYSIS_FILE" 2>/dev/null

# Check for database issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Database Issues ===" >> "$ANALYSIS_FILE"
docker logs $CONTAINER_NAME --tail 1000 2>&1 | grep -i "database\|sqlite\|corrupt\|locked\|malformed\|disk.*full" | tail -20 >> "$ANALYSIS_FILE" 2>/dev/null

# Check for network issues
echo "" >> "$ANALYSIS_FILE"  
echo "=== Network Issues ===" >> "$ANALYSIS_FILE"
docker logs $CONTAINER_NAME --tail 1000 2>&1 | grep -i "network\|socket\|connection\|bind\|port\|address already in use" | tail -20 >> "$ANALYSIS_FILE" 2>/dev/null

# Check for permission issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Permission Issues ===" >> "$ANALYSIS_FILE"
docker logs $CONTAINER_NAME --tail 1000 2>&1 | grep -i "permission denied\|access denied\|operation not permitted" | tail -20 >> "$ANALYSIS_FILE" 2>/dev/null

# System resource info
echo "" >> "$ANALYSIS_FILE"
echo "=== System Resources ===" >> "$ANALYSIS_FILE"
save_output "system_resources.txt" "free -h && echo '' && df -h && echo '' && uptime && echo '' && iostat -x 1 2 2>/dev/null || echo 'iostat not available'"
cat "$OUTPUT_DIR/system_resources.txt" >> "$ANALYSIS_FILE"

# Check system load averages
LOAD_AVG=$(uptime | awk -F'load average:' '{print $2}')
echo "Load averages: $LOAD_AVG" >> "$ANALYSIS_FILE"

# Check for zombie processes
ZOMBIES=$(ps aux | grep " Z " | grep -v grep | wc -l)
if [ "$ZOMBIES" -gt 0 ]; then
    echo "⚠️  Found $ZOMBIES zombie processes" | tee -a "$ANALYSIS_FILE"
    ps aux | grep " Z " | grep -v grep >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check swap usage (only if bc is available)
if command -v bc &> /dev/null; then
    SWAP_USED=$(free | grep Swap | awk '{print ($3/$2)*100}' 2>/dev/null)
    if [ ! -z "$SWAP_USED" ] && [ $(echo "$SWAP_USED > 80" | bc 2>/dev/null) = "1" ]; then
        echo "⚠️  High swap usage: ${SWAP_USED}%" | tee -a "$ANALYSIS_FILE"
        ISSUES_FOUND=1
    fi
fi

# Search for crash patterns in Plex logs (expanded)
if [ -f "$OUTPUT_DIR/plex_logs.tar.gz" ]; then
    echo "" >> "$ANALYSIS_FILE"
    echo "=== Plex Log Analysis ===" >> "$ANALYSIS_FILE"
    
    # Extract and search for various error patterns
    PLEX_PATTERNS="error\|fatal\|crash\|panic\|exception\|abort\|segment\|corrupt\|failed\|timeout\|deadlock\|hung\|killed\|terminate\|shutdown\|emergency\|critical"
    tar -xzf "$OUTPUT_DIR/plex_logs.tar.gz" -O 2>/dev/null | grep -i "$PLEX_PATTERNS" | tail -50 >> "$ANALYSIS_FILE" 2>/dev/null
    
    # Check for specific Plex issues
    echo "" >> "$ANALYSIS_FILE"
    echo "=== Plex-Specific Issues ===" >> "$ANALYSIS_FILE"
    tar -xzf "$OUTPUT_DIR/plex_logs.tar.gz" -O 2>/dev/null | grep -i "transcoder.*error\|database.*lock\|migration.*fail\|update.*fail\|plugin.*crash" | tail -20 >> "$ANALYSIS_FILE" 2>/dev/null
fi

# Check systemd logs from host logs if available
if [ -d "/hostlogs" ]; then
    echo "" >> "$ANALYSIS_FILE"
    echo "=== System Critical Errors ===" >> "$ANALYSIS_FILE"
    grep -i "docker.*$CONTAINER_NAME.*error\|plex.*error\|$CONTAINER_NAME.*fail" /hostlogs/syslog /hostlogs/messages 2>/dev/null | tail -30 >> "$ANALYSIS_FILE"
fi

# Check for hung processes and thread issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Process State Analysis ===" >> "$ANALYSIS_FILE"
docker exec $CONTAINER_NAME ps aux 2>/dev/null | grep -E "D\s+|Z\s+" >> "$ANALYSIS_FILE" 2>/dev/null

# Check for stuck threads
echo "" >> "$ANALYSIS_FILE"
echo "=== Thread Analysis ===" >> "$ANALYSIS_FILE"
# Get stack traces for Plex processes
for pid in $(docker exec $CONTAINER_NAME sh -c 'ps aux | grep Plex | grep -v grep' 2>/dev/null | awk '{print $2}'); do
    echo "PID $pid:" >> "$ANALYSIS_FILE"
    docker exec $CONTAINER_NAME cat "/proc/$pid/stack" 2>/dev/null | head -20 >> "$ANALYSIS_FILE" 2>/dev/null
done

# Check file handles and limits
FD_COUNT=$(docker exec $CONTAINER_NAME sh -c 'ls /proc/*/fd 2>/dev/null | wc -l' 2>/dev/null)
FD_LIMIT=$(docker exec $CONTAINER_NAME sh -c 'cat /proc/1/limits | grep "open files"' 2>/dev/null | awk '{print $4}')
if [ ! -z "$FD_COUNT" ] && [ ! -z "$FD_LIMIT" ]; then
    if command -v bc &> /dev/null; then
        FD_PERCENT=$(echo "scale=2; $FD_COUNT * 100 / $FD_LIMIT" | bc 2>/dev/null)
        echo "File descriptors: $FD_COUNT / $FD_LIMIT ($FD_PERCENT%)" >> "$ANALYSIS_FILE"
        if [ $(echo "$FD_PERCENT > 80" | bc 2>/dev/null) = "1" ]; then
            echo "⚠️  High file descriptor usage!" | tee -a "$ANALYSIS_FILE"
            ISSUES_FOUND=1
        fi
    else
        echo "File descriptors: $FD_COUNT / $FD_LIMIT" >> "$ANALYSIS_FILE"
    fi
fi

# Check for strace/ltrace output if process is hung
echo "" >> "$ANALYSIS_FILE"
echo "=== Checking for hung process activity ===" >> "$ANALYSIS_FILE"
PLEX_PID=$(docker exec $CONTAINER_NAME sh -c 'ps aux | grep "Plex Media Server" | grep -v grep | head -1' 2>/dev/null | awk '{print $2}')
if [ ! -z "$PLEX_PID" ]; then
    echo "Attempting to trace main Plex process (PID: $PLEX_PID)..." >> "$ANALYSIS_FILE"
    echo "Process tracing skipped (strace not available in container)" >> "$ANALYSIS_FILE"
fi

# Check if library scan was active during issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Library Scanner Check ===" >> "$ANALYSIS_FILE"
if docker exec $CONTAINER_NAME sh -c 'ps aux | grep "Plex Media Scanner" | grep -v grep' &>/dev/null; then
    echo "⚠️  Active library scan detected - this can cause hangs/crashes" | tee -a "$ANALYSIS_FILE"
    docker exec $CONTAINER_NAME ps aux | grep "Plex Media Scanner" >> "$ANALYSIS_FILE"
    ISSUES_FOUND=1
fi

# Check IPv6 status (can cause hangs)
if [ -f "$OUTPUT_DIR/ipv6_disabled.txt" ]; then
    IPV6_STATUS=$(cat "$OUTPUT_DIR/ipv6_disabled.txt" 2>/dev/null)
    if [ "$IPV6_STATUS" = "0" ]; then
        echo "Note: IPv6 is enabled - can cause connectivity issues" >> "$ANALYSIS_FILE"
    fi
fi

# Summary
echo "" >> "$ANALYSIS_FILE"
echo "=== SUMMARY ===" >> "$ANALYSIS_FILE"
if [ "$ISSUES_FOUND" -eq 1 ]; then
    echo "⚠️  ISSUES DETECTED - See details above" >> "$ANALYSIS_FILE"
else
    echo "No obvious issues found - full logs collected for manual analysis" >> "$ANALYSIS_FILE"
fi

echo ""
echo "=== Creating Archive ==="

# Create compressed archive in current directory
tar czf "$ARCHIVE_NAME" "$OUTPUT_DIR"

echo ""
echo "=== Diagnostics Complete ==="
echo ""
echo "📊 Quick Analysis:"
cat "$ANALYSIS_FILE" | grep "⚠️\|✓\|Container\|Memory"
echo ""
echo "📦 Full diagnostics saved to: $(pwd)/$ARCHIVE_NAME"
echo ""
echo "Please send the file: $(pwd)/$ARCHIVE_NAME"
echo "File size: $(du -h $ARCHIVE_NAME | cut -f1)"
echo ""

# Cleanup temporary directory
rm -rf "$OUTPUT_DIR"