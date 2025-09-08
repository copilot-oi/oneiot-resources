#!/bin/bash

# Post-deployment configuration script for new Vault server
# Run this after Terraform deployment and restoration

set -e

# Configuration
DOMAIN_NAME="${1:-devops-vault.firewires.net}"
BACKUP_BUCKET="${2:-vault-backups-prod-firewires}"
VAULT_ADDR="http://127.0.0.1:8200"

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

log "Configuring Vault server: $DOMAIN_NAME"

# Create Vault configuration
log "Creating Vault configuration..."
sudo tee /etc/vault.d/vault.hcl > /dev/null << EOF
ui = true
disable_mlock = false

storage "raft" {
  path    = "/opt/vault/data/raft"
  node_id = "vault-prod-$(hostname)"
  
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

# Telemetry
telemetry {
  prometheus_retention_time = "30s"
  disable_hostname = true
}

log_level = "INFO"
log_file = "/opt/vault/logs/vault.log"
log_rotate_duration = "24h"
log_rotate_max_files = 15
EOF

sudo chown vault:vault /etc/vault.d/vault.hcl
sudo chmod 640 /etc/vault.d/vault.hcl

# Create HAProxy configuration
log "Creating HAProxy configuration..."
sudo tee /etc/haproxy/haproxy.cfg > /dev/null << EOF
global
    log stdout local0
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin expose-fd listeners
    stats timeout 30s
    user haproxy
    group haproxy
    daemon
    
    # SSL Configuration
    ssl-default-bind-ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets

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
    errorfile 400 /etc/haproxy/errors/400.http
    errorfile 403 /etc/haproxy/errors/403.http
    errorfile 408 /etc/haproxy/errors/408.http
    errorfile 500 /etc/haproxy/errors/500.http
    errorfile 502 /etc/haproxy/errors/502.http
    errorfile 503 /etc/haproxy/errors/503.http
    errorfile 504 /etc/haproxy/errors/504.http

frontend vault_frontend
    bind *:443 ssl crt /etc/haproxy/certs/${DOMAIN_NAME}.pem
    bind *:80
    
    # Redirect HTTP to HTTPS
    redirect scheme https code 301 if !{ ssl_fc }
    
    # Security headers
    http-response set-header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
    http-response set-header X-Content-Type-Options "nosniff"
    http-response set-header X-Frame-Options "DENY"
    http-response set-header X-XSS-Protection "1; mode=block"
    
    default_backend vault_backend

backend vault_backend
    balance roundrobin
    option httpchk GET /v1/sys/health
    http-check expect status 200
    server vault1 127.0.0.1:8200 check inter 5s fall 3 rise 2

# Stats page (optional)
listen stats
    bind *:8080
    stats enable
    stats uri /stats
    stats refresh 30s
    stats admin if TRUE
EOF

# Generate SSL certificate using Let's Encrypt
log "Setting up SSL certificate..."
if [ ! -f "/etc/letsencrypt/live/${DOMAIN_NAME}/fullchain.pem" ]; then
    log "Requesting new SSL certificate for ${DOMAIN_NAME}..."
    sudo certbot certonly --manual --preferred-challenges dns -d "${DOMAIN_NAME}"
fi

# Create combined certificate for HAProxy
log "Creating combined certificate for HAProxy..."
sudo mkdir -p /etc/haproxy/certs
sudo cat "/etc/letsencrypt/live/${DOMAIN_NAME}/fullchain.pem" \
     "/etc/letsencrypt/live/${DOMAIN_NAME}/privkey.pem" | \
     sudo tee "/etc/haproxy/certs/${DOMAIN_NAME}.pem" > /dev/null
sudo chmod 600 "/etc/haproxy/certs/${DOMAIN_NAME}.pem"

# Create backup script
log "Creating backup script..."
sudo tee /opt/vault/bkp-script/backup-script.sh > /dev/null << EOF
#!/bin/bash

# Vault Backup Script for Production
set -e

# Configuration
BACKUP_DIR="/opt/vault/backups"
DATE=\$(date +%Y%m%d_%H%M%S)
BACKUP_FILE="vault-backup-\${DATE}.tar.gz"
S3_BUCKET="${BACKUP_BUCKET}"
VAULT_ADDR="http://127.0.0.1:8200"

# Create backup directory
mkdir -p \$BACKUP_DIR
cd \$BACKUP_DIR

# Create Vault snapshot
echo "Creating Vault snapshot..."
vault operator raft snapshot save "vault-snapshot-\${DATE}.snap"

# Backup configuration files
echo "Backing up configuration..."
tar -czf \$BACKUP_FILE \\
    --exclude="/opt/vault/data/raft/raft.db*" \\
    -C / \\
    opt/vault/data \\
    etc/vault.d \\
    etc/haproxy \\
    etc/letsencrypt \\
    "opt/vault/vault-snapshot-\${DATE}.snap"

# Upload to S3
echo "Uploading to S3..."
aws s3 cp "\$BACKUP_FILE" "s3://\$S3_BUCKET/prod/\$BACKUP_FILE"

# Cleanup local files older than 7 days
echo "Cleaning up old backups..."
find \$BACKUP_DIR -name "vault-backup-*.tar.gz" -mtime +7 -delete
find \$BACKUP_DIR -name "vault-snapshot-*.snap" -mtime +7 -delete

# Cleanup S3 files older than 30 days (optional)
aws s3 ls "s3://\$S3_BUCKET/prod/" | while read -r line; do
    createDate=\$(echo "\$line" | awk '{print \$1" "\$2}')
    createDate=\$(date -d"\$createDate" +%s)
    olderThan=\$(date -d"30 days ago" +%s)
    if [[ \$createDate -lt \$olderThan ]]; then
        fileName=\$(echo "\$line" | awk '{print \$4}')
        if [[ \$fileName != "" ]]; then
            aws s3 rm "s3://\$S3_BUCKET/prod/\$fileName"
            echo "Deleted old backup: \$fileName"
        fi
    fi
done

echo "Backup completed: \$BACKUP_FILE"
EOF

sudo chmod +x /opt/vault/bkp-script/backup-script.sh

# Create certificate renewal script
log "Creating certificate renewal script..."
sudo tee /opt/vault/bkp-script/renew-cert.sh > /dev/null << EOF
#!/bin/bash

# Certificate renewal script
DOMAIN="${DOMAIN_NAME}"

# Renew certificate
certbot renew --quiet

# Update HAProxy certificate if renewed
if [ -f "/etc/letsencrypt/live/\$DOMAIN/fullchain.pem" ]; then
    cat "/etc/letsencrypt/live/\$DOMAIN/fullchain.pem" \\
        "/etc/letsencrypt/live/\$DOMAIN/privkey.pem" > \\
        "/etc/haproxy/certs/\$DOMAIN.pem"
    
    # Reload HAProxy
    systemctl reload haproxy
    
    echo "Certificate renewed and HAProxy reloaded"
fi
EOF

sudo chmod +x /opt/vault/bkp-script/renew-cert.sh

# Set up cron jobs
log "Setting up cron jobs..."
(crontab -l 2>/dev/null; echo "0 2 * * * /opt/vault/bkp-script/backup-script.sh") | crontab -
(crontab -l 2>/dev/null; echo "0 3 * * 0 /opt/vault/bkp-script/renew-cert.sh") | crontab -

# Start and enable services
log "Starting services..."
sudo systemctl daemon-reload
sudo systemctl enable vault
sudo systemctl enable haproxy
sudo systemctl start vault
sudo systemctl start haproxy

# Wait for Vault to be ready
log "Waiting for Vault to start..."
export VAULT_ADDR="$VAULT_ADDR"
for i in {1..30}; do
    if vault status > /dev/null 2>&1; then
        break
    fi
    log "Waiting for Vault... ($i/30)"
    sleep 2
done

# Display status
log "Checking service status..."
sudo systemctl status vault --no-pager -l
sudo systemctl status haproxy --no-pager -l

# Display information
log "Configuration completed!"
log ""
log "Service Information:"
log "- Vault Address: http://$(hostname -I | awk '{print $1}'):8200"
log "- Vault UI: https://$DOMAIN_NAME"
log "- HAProxy Stats: http://$(hostname -I | awk '{print $1}'):8080/stats"
log ""
log "Next Steps:"
log "1. Update DNS to point $DOMAIN_NAME to $(hostname -I | awk '{print $1}')"
log "2. Initialize Vault if this is a new cluster: vault operator init"
log "3. Unseal Vault: vault operator unseal"
log "4. Test backup script: /opt/vault/bkp-script/backup-script.sh"
log "5. Monitor logs: journalctl -u vault -f"
log ""
log "Important files:"
log "- Vault config: /etc/vault.d/vault.hcl"
log "- HAProxy config: /etc/haproxy/haproxy.cfg"
log "- Backup script: /opt/vault/bkp-script/backup-script.sh"
log "- SSL certificate: /etc/haproxy/certs/${DOMAIN_NAME}.pem"
EOF