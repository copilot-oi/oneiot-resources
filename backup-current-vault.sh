#!/bin/bash

# Vault Backup Script for Migration
# This script creates a comprehensive backup of the current Vault server

set -e

# Configuration
BACKUP_DIR="/tmp/vault-migration-backup"
DATE=$(date +%Y%m%d_%H%M%S)
BACKUP_NAME="vault-migration-backup-${DATE}"
VAULT_ADDR="${VAULT_ADDR:-http://127.0.0.1:8200}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() {
    echo -e "${GREEN}[$(date +'%Y-%m-%d %H:%M:%S')] $1${NC}"
}

warn() {
    echo -e "${YELLOW}[$(date +'%Y-%m-%d %H:%M:%S')] WARNING: $1${NC}"
}

error() {
    echo -e "${RED}[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $1${NC}"
    exit 1
}

# Create backup directory
log "Creating backup directory..."
mkdir -p "$BACKUP_DIR/$BACKUP_NAME"
cd "$BACKUP_DIR/$BACKUP_NAME"

# Check Vault status
log "Checking Vault status..."
if ! vault status > vault-status.txt 2>&1; then
    error "Vault is not accessible. Please check Vault server."
fi

# Backup Vault configuration
log "Backing up Vault configuration..."
mkdir -p config
sudo cp -r /etc/vault.d/* config/ 2>/dev/null || warn "Could not backup /etc/vault.d"

# Backup Vault data (Raft storage)
log "Backing up Vault data..."
mkdir -p data
sudo cp -r /opt/vault/data/* data/ 2>/dev/null || warn "Could not backup /opt/vault/data"
sudo cp -r /opt/vault/raft/* data/raft/ 2>/dev/null || warn "Could not backup /opt/vault/raft"

# Backup TLS certificates
log "Backing up TLS certificates..."
mkdir -p tls
sudo cp -r /opt/vault/tls/* tls/ 2>/dev/null || warn "Could not backup /opt/vault/tls"

# Backup HAProxy configuration
log "Backing up HAProxy configuration..."
mkdir -p haproxy
sudo cp -r /etc/haproxy/* haproxy/ 2>/dev/null || warn "Could not backup /etc/haproxy"

# Backup SSL certificates from Let's Encrypt
log "Backing up Let's Encrypt certificates..."
mkdir -p letsencrypt
sudo cp -r /etc/letsencrypt/* letsencrypt/ 2>/dev/null || warn "Could not backup /etc/letsencrypt"

# Backup custom scripts
log "Backing up custom scripts..."
mkdir -p scripts
cp ~/vault-bkp.sh scripts/ 2>/dev/null || warn "Could not backup vault-bkp.sh"
sudo cp -r /opt/vault/bkp-script/* scripts/ 2>/dev/null || warn "Could not backup /opt/vault/bkp-script"

# Get current crontab
log "Backing up crontab..."
crontab -l > crontab-backup.txt 2>/dev/null || warn "No crontab found"

# Create Vault snapshot (if unsealed)
log "Creating Vault snapshot..."
if vault status | grep -q "Sealed.*false"; then
    log "Vault is unsealed, creating snapshot..."
    vault operator raft snapshot save vault-snapshot.snap || warn "Could not create Vault snapshot"
else
    warn "Vault is sealed, skipping snapshot creation"
fi

# Save system information
log "Saving system information..."
{
    echo "=== SYSTEM INFORMATION ==="
    uname -a
    echo -e "\n=== VAULT VERSION ==="
    vault version
    echo -e "\n=== HAPROXY VERSION ==="
    haproxy -v
    echo -e "\n=== DISK USAGE ==="
    df -h
    echo -e "\n=== MEMORY INFO ==="
    free -h
    echo -e "\n=== NETWORK INFO ==="
    ip addr show
    echo -e "\n=== PROCESSES ==="
    ps aux | grep -E "(vault|haproxy)" | grep -v grep
    echo -e "\n=== VAULT LOGS (last 50 lines) ==="
    journalctl -u vault --no-pager -n 50
} > system-info.txt

# Create migration notes
cat > migration-notes.txt << EOF
VAULT MIGRATION BACKUP
======================
Created: $(date)
Source Server: $(hostname)
Source IP: $(hostname -I | awk '{print $1}')
Vault Address: $VAULT_ADDR

IMPORTANT FILES:
- vault-snapshot.snap: Vault data snapshot (if created)
- config/: Vault configuration files
- data/: Vault data directory
- tls/: SSL certificates for Vault
- haproxy/: HAProxy configuration
- letsencrypt/: Let's Encrypt certificates
- scripts/: Custom backup scripts
- system-info.txt: System information
- vault-status.txt: Vault status at backup time

RESTORATION NOTES:
1. Install Vault and HAProxy on new server
2. Restore configuration files
3. Restore TLS certificates
4. Configure HAProxy
5. Start services
6. Restore Vault data using snapshot
7. Update DNS records
8. Test functionality

SECURITY NOTES:
- This backup contains sensitive data
- Encrypt before transferring
- Delete after successful migration
- Update all credentials after migration
EOF

# Fix permissions for backup files
sudo chown -R $(whoami):$(whoami) "$BACKUP_DIR/$BACKUP_NAME"

# Create compressed archive
log "Creating compressed backup archive..."
cd "$BACKUP_DIR"
tar -czf "${BACKUP_NAME}.tar.gz" "$BACKUP_NAME"

# Calculate checksums
log "Calculating checksums..."
sha256sum "${BACKUP_NAME}.tar.gz" > "${BACKUP_NAME}.tar.gz.sha256"

log "Backup completed successfully!"
log "Backup file: $BACKUP_DIR/${BACKUP_NAME}.tar.gz"
log "Checksum file: $BACKUP_DIR/${BACKUP_NAME}.tar.gz.sha256"
log ""
log "Next steps:"
log "1. Securely transfer backup to new environment"
log "2. Verify checksum after transfer"
log "3. Run restoration script on new server"

# Display backup size
BACKUP_SIZE=$(du -h "$BACKUP_DIR/${BACKUP_NAME}.tar.gz" | cut -f1)
log "Backup size: $BACKUP_SIZE"