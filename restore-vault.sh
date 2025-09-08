#!/bin/bash

# Vault Restoration Script for Migration
# This script restores Vault from backup on the new Lightsail instance

set -e

# Configuration
BACKUP_FILE="$1"
VAULT_ADDR="http://127.0.0.1:8200"
DOMAIN_NAME="${2:-devops-vault.firewires.net}"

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

# Check if backup file is provided
if [ -z "$BACKUP_FILE" ]; then
    error "Usage: $0 <backup-file.tar.gz> [domain-name]"
fi

# Check if backup file exists
if [ ! -f "$BACKUP_FILE" ]; then
    error "Backup file not found: $BACKUP_FILE"
fi

log "Starting Vault restoration from: $BACKUP_FILE"
log "Domain name: $DOMAIN_NAME"

# Verify checksum if available
if [ -f "${BACKUP_FILE}.sha256" ]; then
    log "Verifying backup checksum..."
    if sha256sum -c "${BACKUP_FILE}.sha256"; then
        log "Checksum verification passed"
    else
        error "Checksum verification failed"
    fi
else
    warn "No checksum file found, skipping verification"
fi

# Extract backup
log "Extracting backup archive..."
WORK_DIR="/tmp/vault-restoration"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"
tar -xzf "$BACKUP_FILE"

# Find extracted directory
BACKUP_DIR=$(find . -maxdepth 1 -type d -name "vault-migration-backup-*" | head -1)
if [ -z "$BACKUP_DIR" ]; then
    error "Could not find backup directory in archive"
fi

cd "$BACKUP_DIR"
log "Working with backup: $BACKUP_DIR"

# Stop services
log "Stopping Vault and HAProxy services..."
sudo systemctl stop vault || warn "Vault service not running"
sudo systemctl stop haproxy || warn "HAProxy service not running"

# Restore Vault configuration
log "Restoring Vault configuration..."
if [ -d "config" ]; then
    sudo cp -r config/* /etc/vault.d/
    sudo chown -R vault:vault /etc/vault.d
    sudo chmod 640 /etc/vault.d/vault.hcl
fi

# Restore Vault data
log "Restoring Vault data..."
if [ -d "data" ]; then
    sudo rm -rf /opt/vault/data/*
    sudo rm -rf /opt/vault/raft/*
    sudo cp -r data/* /opt/vault/data/ 2>/dev/null || true
    if [ -d "data/raft" ]; then
        sudo cp -r data/raft/* /opt/vault/raft/ 2>/dev/null || true
    fi
    sudo chown -R vault:vault /opt/vault/data
    sudo chown -R vault:vault /opt/vault/raft
fi

# Restore TLS certificates
log "Restoring TLS certificates..."
if [ -d "tls" ]; then
    sudo cp -r tls/* /opt/vault/tls/
    sudo chown -R vault:vault /opt/vault/tls
    sudo chmod 600 /opt/vault/tls/*
fi

# Restore HAProxy configuration
log "Restoring HAProxy configuration..."
if [ -d "haproxy" ]; then
    sudo cp -r haproxy/* /etc/haproxy/
    sudo chmod 644 /etc/haproxy/haproxy.cfg
    if [ -d "/etc/haproxy/certs" ]; then
        sudo chmod 600 /etc/haproxy/certs/*
    fi
fi

# Restore Let's Encrypt certificates
log "Restoring Let's Encrypt certificates..."
if [ -d "letsencrypt" ]; then
    sudo cp -r letsencrypt/* /etc/letsencrypt/
    sudo chown -R root:root /etc/letsencrypt
fi

# Restore custom scripts
log "Restoring custom scripts..."
if [ -d "scripts" ]; then
    sudo cp -r scripts/* /opt/vault/bkp-script/
    sudo chmod +x /opt/vault/bkp-script/*.sh 2>/dev/null || true
fi

# Create Vault configuration if not exists
if [ ! -f "/etc/vault.d/vault.hcl" ]; then
    log "Creating default Vault configuration..."
    sudo tee /etc/vault.d/vault.hcl > /dev/null << EOF
ui = true
disable_mlock = false

storage "raft" {
  path    = "/opt/vault/data/raft"
  node_id = "vault-$(hostname)"
  
  retry_join {
    leader_api_addr = "http://127.0.0.1:8200"
  }
}

cluster_addr = "https://127.0.0.1:8201"
api_addr = "http://127.0.0.1:8200"

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = 1
}

log_level = "INFO"
EOF
    sudo chown vault:vault /etc/vault.d/vault.hcl
    sudo chmod 640 /etc/vault.d/vault.hcl
fi

# Create HAProxy configuration if not exists
if [ ! -f "/etc/haproxy/haproxy.cfg" ]; then
    log "Creating default HAProxy configuration..."
    sudo tee /etc/haproxy/haproxy.cfg > /dev/null << EOF
global
    log stdout local0
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin
    stats timeout 30s
    user haproxy
    group haproxy
    daemon

defaults
    mode http
    log global
    option httplog
    option dontlognull
    option log-health-checks
    option forwardfor
    option http-server-close
    timeout connect 5000
    timeout client 50000
    timeout server 50000

frontend vault_frontend
    bind *:443 ssl crt /etc/haproxy/certs/${DOMAIN_NAME}.pem
    bind *:80
    redirect scheme https if !{ ssl_fc }
    default_backend vault_backend

backend vault_backend
    balance roundrobin
    option httpchk GET /v1/sys/health
    server vault1 127.0.0.1:8200 check inter 5s
EOF
fi

# Start Vault service
log "Starting Vault service..."
sudo systemctl start vault
sleep 5

# Check Vault status
log "Checking Vault status..."
export VAULT_ADDR="$VAULT_ADDR"

# Wait for Vault to be ready
for i in {1..30}; do
    if vault status > /dev/null 2>&1; then
        break
    fi
    log "Waiting for Vault to start... ($i/30)"
    sleep 2
done

# Restore from snapshot if available
if [ -f "vault-snapshot.snap" ]; then
    log "Restoring from Vault snapshot..."
    vault operator raft snapshot restore vault-snapshot.snap || warn "Could not restore snapshot"
fi

# Start HAProxy service
log "Starting HAProxy service..."
sudo systemctl start haproxy

# Restore crontab if available
if [ -f "crontab-backup.txt" ]; then
    log "Restoring crontab..."
    crontab crontab-backup.txt || warn "Could not restore crontab"
fi

# Enable services
log "Enabling services..."
sudo systemctl enable vault
sudo systemctl enable haproxy

# Display status
log "Checking services status..."
echo "=== Vault Status ==="
vault status || true
echo ""
echo "=== HAProxy Status ==="
sudo systemctl status haproxy --no-pager -l || true

# Display next steps
log "Restoration completed!"
log ""
log "Next steps:"
log "1. Update DNS records to point $DOMAIN_NAME to this server"
log "2. Verify SSL certificates are working"
log "3. Test Vault functionality"
log "4. Update backup scripts with new server details"
log "5. Initialize Vault if this is a new cluster"
log ""
log "Important URLs:"
log "- Vault API: http://$(hostname -I | awk '{print $1}'):8200"
log "- Vault UI: https://$DOMAIN_NAME"
log ""
warn "Remember to:"
warn "- Update all service credentials"
warn "- Configure monitoring"
warn "- Test backup procedures"
warn "- Update documentation"