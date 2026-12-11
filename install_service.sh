#!/bin/bash
set -e

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Helper functions
print_step() {
    echo -e "${BLUE}[$(date +%H:%M:%S)]${NC} $1"
}

print_success() {
    echo -e "${GREEN}✓${NC} $1"
}

print_error() {
    echo -e "${RED}✗${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
}

# Check for root
if [ "$EUID" -ne 0 ]; then 
  print_error "Please run as root: sudo ./install_service.sh"
  exit 1
fi

echo ""
echo -e "${GREEN}╔═══════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║  Network Router Service Installer        ║${NC}"
echo -e "${GREEN}╚═══════════════════════════════════════════╝${NC}"
echo ""

# Define paths
BINARY_NAME="network-router"
BUILD_PATH="./build/$BINARY_NAME"
INSTALL_BIN_PATH="/usr/local/bin/$BINARY_NAME"
CONFIG_SRC="./config.yaml"
CONFIG_DIR="/usr/local/etc/network-router"
CONFIG_DEST="$CONFIG_DIR/config.yaml"
STATE_DIR="/usr/local/var/network-router"
DAEMON_PLIST_SRC="./com.bez.network-router.plist"
DAEMON_PLIST_DEST="/Library/LaunchDaemons/com.bez.network-router.plist"
TRAY_PLIST_SRC="./com.bez.network-router.tray.plist"
TRAY_PLIST_DEST="$HOME/Library/LaunchAgents/com.bez.network-router.tray.plist"

# Get the real user (not root)
if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ]; then
    REAL_USER="$SUDO_USER"
elif [ -n "$USER" ] && [ "$USER" != "root" ]; then
    REAL_USER="$USER"
else
    # Try to detect the console user
    REAL_USER=$(stat -f "%Su" /dev/console)
fi
REAL_HOME=$(eval echo ~$REAL_USER)

# Validate we found a real user
if [ "$REAL_USER" = "root" ] || [ -z "$REAL_USER" ]; then
    print_error "Cannot determine real user. Please run with: sudo -u <user> ./install_service.sh"
    exit 1
fi

REAL_UID=$(id -u "$REAL_USER")

print_step "Installing for user: $REAL_USER (home: $REAL_HOME)"

# 1. Build (with auto-build)
print_step "Checking binary..."
if [ ! -f "$BUILD_PATH" ]; then
    print_warning "Binary not found. Building from source..."
    if ! command -v go &> /dev/null; then
        print_error "Go is not installed. Please install Go first."
        exit 1
    fi
    go build -o "$BUILD_PATH" main.go
    print_success "Build completed"
else
    print_success "Binary found at $BUILD_PATH"
fi

# 2. Install Binary
print_step "Installing binary..."
cp "$BUILD_PATH" "$INSTALL_BIN_PATH"
chmod +x "$INSTALL_BIN_PATH"
print_success "Binary installed to $INSTALL_BIN_PATH"

# 3. Install Config
print_step "Installing configuration..."
mkdir -p "$CONFIG_DIR"
if [ -f "$CONFIG_DEST" ]; then
    print_warning "Existing config found, creating backup..."
    cp "$CONFIG_DEST" "${CONFIG_DEST}.backup.$(date +%Y%m%d_%H%M%S)"
    print_success "Backup created"
fi
cp "$CONFIG_SRC" "$CONFIG_DEST"
print_success "Config installed to $CONFIG_DEST"

# 3.1 State directory. Routes the daemon installs are recorded here so they can
# be removed after a restart or a crash. It must be a stable location: TMPDIR
# differs between a root LaunchDaemon and an interactive sudo shell, which used
# to make the daemon lose track of routes it had installed.
print_step "Preparing state directory..."
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
chown root:wheel "$STATE_DIR"
print_success "State directory ready at $STATE_DIR"

# 4. Install Service Definition
print_step "Installing daemon service (root)..."
cp "$DAEMON_PLIST_SRC" "$DAEMON_PLIST_DEST"
chmod 644 "$DAEMON_PLIST_DEST"
chown root:wheel "$DAEMON_PLIST_DEST"
print_success "Daemon plist installed"

# 5. Install Tray LaunchAgent Template (for user to enable later)
print_step "Installing tray agent template..."
TRAY_PLIST_TEMPLATE="$CONFIG_DIR/tray-agent.plist"
cp "$TRAY_PLIST_SRC" "$TRAY_PLIST_TEMPLATE"
chmod 644 "$TRAY_PLIST_TEMPLATE"
print_success "Tray agent template installed at $TRAY_PLIST_TEMPLATE"

# 6. Load Daemon Service
print_step "Starting daemon service..."

# Check if already loaded
if launchctl list | grep -q "com.bez.network-router"; then
    print_warning "Service already loaded, unloading first..."
    launchctl bootout system/com.bez.network-router 2>/dev/null || true
    launchctl unload "$DAEMON_PLIST_DEST" 2>/dev/null || true
    # The daemon removes its routes on SIGTERM, so give it time before
    # SIGKILL. The anchored pattern matches only the installed binary.
    for _ in 1 2 3 4 5; do
        pgrep -f "^$INSTALL_BIN_PATH daemon" >/dev/null || break
        sleep 1
    done
    pkill -9 -f "^$INSTALL_BIN_PATH daemon" 2>/dev/null || true
fi

# Try bootstrap first, fallback to load
if launchctl bootstrap system "$DAEMON_PLIST_DEST" 2>/dev/null; then
    print_success "Daemon bootstrapped"
elif launchctl load "$DAEMON_PLIST_DEST" 2>/dev/null; then
    print_success "Daemon loaded"
else
    print_error "Failed to start daemon service"
    print_warning "Check logs: /var/log/network-router.log"
    exit 1
fi

sleep 2

# Verify daemon is running
if launchctl list | grep -q "com.bez.network-router"; then
    print_success "Daemon service started"
else
    print_error "Failed to start daemon service"
    print_warning "Check logs: /var/log/network-router.log"
    exit 1
fi

# 7. Health check
print_step "Running health check..."
sleep 1
if [ -S "/tmp/network-router.sock" ]; then
    print_success "IPC socket created"
    # Test connection using launchctl asuser for proper context
    if launchctl asuser "$REAL_UID" sudo -u "$REAL_USER" "$INSTALL_BIN_PATH" status &>/dev/null; then
        print_success "Daemon responding to commands"
    else
        print_warning "Daemon not responding yet (may need more time)"
    fi
else
    print_warning "IPC socket not found (daemon may still be starting)"
fi

# 8. Enable the tray agent for the logged-in user. The command must run in
# the user's GUI session, so launchctl asuser sets the session and sudo -u
# drops root. Without a GUI session (for example over SSH) this fails, and
# the install still succeeds.
print_step "Enabling tray agent..."
TRAY_STATUS="running"
if [ "$REAL_USER" = "root" ]; then
    print_warning "Cannot enable tray for root. Run as a desktop user: network-router tray-enable"
    TRAY_STATUS="not started"
elif launchctl asuser "$REAL_UID" sudo -u "$REAL_USER" "$INSTALL_BIN_PATH" tray-enable; then
    print_success "Tray agent enabled"
else
    print_warning "Could not enable tray (no GUI session?). Run as $REAL_USER: network-router tray-enable"
    TRAY_STATUS="not started"
fi

echo ""
echo -e "${GREEN}╔═══════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║  Installation Complete!                   ║${NC}"
echo -e "${GREEN}╚═══════════════════════════════════════════╝${NC}"
echo ""
echo -e "${BLUE}Services:${NC}"
echo "  • Daemon: com.bez.network-router (running)"
echo "  • Tray:   com.bez.network-router.tray ($TRAY_STATUS)"
echo ""
echo -e "${BLUE}Commands:${NC}"
echo "  • Status:  network-router status"
echo "  • On:      network-router on"
echo "  • Off:     network-router off"
echo "  • Refresh: network-router refresh"
echo ""
echo -e "${BLUE}Logs:${NC}"
echo "  • Daemon: /var/log/network-router.log"
echo "  • Tray:   /tmp/network-router-tray.log"
echo ""
echo ""
echo -e "${BLUE}To hide the tray icon:${NC} network-router tray-disable"
echo ""
