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
    util-linux bc strace net-tools findutils \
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
    docker run --rm \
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
            "/data/Library/Application Support/Plex Media Server/Logs" \
            "/config/Plex Media Server/Logs" \
            "/app/plex/Library/Application Support/Plex Media Server/Logs"; do
    if docker exec $CONTAINER_NAME test -d "$path" 2>/dev/null; then
        PLEX_LOGS_DIR="$path"
        break
    fi
done

if [ -z "$PLEX_LOGS_DIR" ]; then
    echo "WARNING"
    echo "  Could not find Plex logs directory - will continue without Plex logs"
else
    # Check if there are actually any logs
    LOG_COUNT=$(docker exec $CONTAINER_NAME find "$PLEX_LOGS_DIR" -name "*.log" 2>/dev/null | wc -l)
    if [ "$LOG_COUNT" -eq 0 ]; then
        echo "WARNING - Found directory but no log files"
    else
        echo "OK ($LOG_COUNT log files found at $PLEX_LOGS_DIR)"
    fi
fi

# Check host logs access
echo -n "Checking host logs access... "
if [ -d "/hostlogs" ]; then
    if [ -r "/hostlogs/syslog" ] || [ -r "/hostlogs/messages" ]; then
        echo "OK"
    else
        echo "WARNING - Directory mounted but no readable logs"
    fi
else
    echo "WARNING - Host logs not mounted"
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
save_output "cgroup_memory.txt" "cat /sys/fs/cgroup/memory/docker/*/memory.* 2>/dev/null | head -100"
save_output "cgroup_cpu.txt" "cat /sys/fs/cgroup/cpu/docker/*/cpu.* 2>/dev/null | head -100"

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
save_output "fd_count.txt" "docker exec $CONTAINER_NAME bash -c 'ls /proc/*/fd 2>/dev/null | wc -l' 2>/dev/null"

# Check network connections
save_output "netstat.txt" "docker exec $CONTAINER_NAME netstat -tulpn 2>/dev/null || docker exec $CONTAINER_NAME ss -tulpn 2>/dev/null"

echo ""
echo "=== Checking GPU/Hardware Transcoding ==="

# GPU and hardware transcoding checks (MAJOR crash cause)
save_output "gpu_devices.txt" "docker exec $CONTAINER_NAME ls -la /dev/dri 2>/dev/null"
save_output "gpu_errors.txt" "dmesg | grep -i 'i915\|nvidia\|nouveau\|amdgpu\|vaapi\|vdpau\|nvenc\|qsv' | tail -100"
save_output "nvidia_smi.txt" "docker exec $CONTAINER_NAME nvidia-smi 2>/dev/null || echo 'No NVIDIA GPU'"

echo ""
echo "=== Checking Network Mounts ==="

# Network mount checks (SECOND most common crash cause)
save_output "mount_status.txt" "docker exec $CONTAINER_NAME mount | grep -E 'nfs|cifs|smb'"
save_output "mount_hang_test.txt" "docker exec $CONTAINER_NAME timeout 2 bash -c 'mount | grep -E \"nfs|cifs|smb\" | cut -d\" \" -f3 | head -5 | xargs -I {} ls {} 2>&1 | head -10'"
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
save_output "database_sizes.txt" "docker exec $CONTAINER_NAME find /config -name '*.db' -exec ls -lah {} \; 2>/dev/null | head -20"

echo ""
echo "=== Collecting Plex Logs ==="

# Use the PLEX_LOGS_DIR we already found during validation
if [ -z "$PLEX_LOGS_DIR" ]; then
    echo "Skipping Plex logs (directory not found during validation)"
    echo "Could not find Plex logs directory" > "$OUTPUT_DIR/plex_logs_error.txt"
else
    echo "Copying Plex logs from: $PLEX_LOGS_DIR"
    # Copy recent Plex logs from container (last 48 hours)
    docker exec $CONTAINER_NAME bash -c "cd '$PLEX_LOGS_DIR' 2>/dev/null && find . -name '*.log' -mtime -2 -exec tar czf - {} + 2>/dev/null" > "$OUTPUT_DIR/plex_logs.tar.gz" 2>&1
    if [ ! -s "$OUTPUT_DIR/plex_logs.tar.gz" ]; then
        echo "No recent logs (last 48h), getting all logs..."
        # Try getting ANY logs as fallback
        docker exec $CONTAINER_NAME bash -c "cd '$PLEX_LOGS_DIR' 2>/dev/null && tar czf - *.log 2>/dev/null" > "$OUTPUT_DIR/plex_logs_all.tar.gz" 2>&1
    fi
fi

# Get Plex crash reports
echo "Checking for Plex crash reports..."
docker exec $CONTAINER_NAME bash -c "find '/config/Library/Application Support/Plex Media Server/Crash Reports' -type f -mtime -7 -exec tar czf - {} + 2>/dev/null" > "$OUTPUT_DIR/plex_crash_reports.tar.gz" 2>/dev/null || true

# Also check for system crash dumps and core files
echo "Checking for system crash dumps..."
docker exec $CONTAINER_NAME find / -name "core.*" -o -name "*.dmp" -o -name "*.crash" 2>/dev/null | head -20 > "$OUTPUT_DIR/crash_files.txt"

# Check IPv6 issues (causes hangs)
save_output "ipv6_disabled.txt" "docker exec $CONTAINER_NAME cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null"

# Check for active library scan
save_output "active_scan.txt" "docker exec $CONTAINER_NAME pgrep -fa 'Plex Media Scanner' 2>/dev/null"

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
ZOMBIES=$(ps aux | grep -c " Z ")
if [ "$ZOMBIES" -gt 0 ]; then
    echo "⚠️  Found $ZOMBIES zombie processes" | tee -a "$ANALYSIS_FILE"
    ps aux | grep " Z " >> "$ANALYSIS_FILE"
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
docker exec $CONTAINER_NAME bash -c "for pid in \$(pgrep -f 'Plex'); do echo \"PID \$pid:\"; cat /proc/\$pid/stack 2>/dev/null | head -20; done" >> "$ANALYSIS_FILE" 2>/dev/null

# Check file handles and limits
FD_COUNT=$(docker exec $CONTAINER_NAME bash -c 'ls /proc/*/fd 2>/dev/null | wc -l' 2>/dev/null)
FD_LIMIT=$(docker exec $CONTAINER_NAME bash -c 'cat /proc/1/limits | grep "open files" | awk "{print \$4}"' 2>/dev/null)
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
PLEX_PID=$(docker exec $CONTAINER_NAME pgrep -f "Plex Media Server" | head -1 2>/dev/null)
if [ ! -z "$PLEX_PID" ]; then
    echo "Attempting to trace main Plex process (PID: $PLEX_PID)..." >> "$ANALYSIS_FILE"
    timeout 2 docker exec $CONTAINER_NAME strace -p $PLEX_PID -c 2>&1 | head -30 >> "$ANALYSIS_FILE" 2>/dev/null || echo "Could not trace process (this is normal if running)" >> "$ANALYSIS_FILE"
fi

# Check if library scan was active during issues
echo "" >> "$ANALYSIS_FILE"
echo "=== Library Scanner Check ===" >> "$ANALYSIS_FILE"
if docker exec $CONTAINER_NAME pgrep -f "Plex Media Scanner" &>/dev/null; then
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