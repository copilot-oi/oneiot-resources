#!/bin/bash

# Vault Migration Validation Script
# This script performs comprehensive validation of the migrated Vault server

set -e

# Configuration
VAULT_ADDR="${1:-https://devops-vault.firewires.net}"
DOMAIN_NAME="${2:-devops-vault.firewires.net}"
BACKUP_BUCKET="${3:-vault-backups-prod-firewires}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Test results tracking
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_TOTAL=0

log() {
    echo -e "${BLUE}[$(date +'%Y-%m-%d %H:%M:%S')] $1${NC}"
}

success() {
    echo -e "${GREEN}✓ $1${NC}"
    ((TESTS_PASSED++))
    ((TESTS_TOTAL++))
}

failure() {
    echo -e "${RED}✗ $1${NC}"
    ((TESTS_FAILED++))
    ((TESTS_TOTAL++))
}

warn() {
    echo -e "${YELLOW}⚠ $1${NC}"
}

test_command() {
    local description="$1"
    local command="$2"
    local expected_exit_code="${3:-0}"
    
    if eval "$command" > /dev/null 2>&1; then
        if [ $? -eq $expected_exit_code ]; then
            success "$description"
        else
            failure "$description (unexpected exit code)"
        fi
    else
        failure "$description (command failed)"
    fi
}

log "Starting Vault Migration Validation"
log "Vault Address: $VAULT_ADDR"
log "Domain: $DOMAIN_NAME"
log "Backup Bucket: $BACKUP_BUCKET"
log "================================================="

# Set Vault address for CLI commands
export VAULT_ADDR="$VAULT_ADDR"

# Basic connectivity tests
log "Testing Basic Connectivity..."

# DNS Resolution
test_command "DNS Resolution" "nslookup $DOMAIN_NAME"

# HTTPS Connectivity
test_command "HTTPS Connectivity" "curl -sSf -k $VAULT_ADDR/v1/sys/health"

# HTTP to HTTPS Redirect
if curl -sI http://$DOMAIN_NAME | grep -q "301\|302"; then
    success "HTTP to HTTPS Redirect"
else
    failure "HTTP to HTTPS Redirect"
fi

# SSL Certificate Tests
log "Testing SSL Certificate..."

# Certificate Validity
if openssl s_client -connect $DOMAIN_NAME:443 -servername $DOMAIN_NAME </dev/null 2>/dev/null | openssl x509 -noout -dates | grep -q "notAfter"; then
    success "SSL Certificate Valid"
else
    failure "SSL Certificate Invalid"
fi

# Certificate Chain
if openssl s_client -connect $DOMAIN_NAME:443 -servername $DOMAIN_NAME -verify_return_error </dev/null 2>/dev/null; then
    success "SSL Certificate Chain Valid"
else
    failure "SSL Certificate Chain Invalid"
fi

# Service Health Tests
log "Testing Service Health..."

# Vault Service Status
if systemctl is-active vault >/dev/null 2>&1; then
    success "Vault Service Running"
else
    failure "Vault Service Not Running"
fi

# HAProxy Service Status
if systemctl is-active haproxy >/dev/null 2>&1; then
    success "HAProxy Service Running"
else
    failure "HAProxy Service Not Running"
fi

# Vault API Health
test_command "Vault API Health" "vault status"

# Vault Functional Tests
log "Testing Vault Functionality..."

# Check if Vault is unsealed
if vault status | grep -q "Sealed.*false"; then
    success "Vault is Unsealed"
    
    # Test authentication (if token is available)
    if [ ! -z "$VAULT_TOKEN" ]; then
        test_command "Vault Authentication" "vault auth -method=token"
        test_command "Vault Secrets List" "vault secrets list"
        test_command "Vault Policies List" "vault policy list"
    else
        warn "VAULT_TOKEN not set, skipping authenticated tests"
    fi
else
    warn "Vault is Sealed - some tests will be skipped"
fi

# Performance Tests
log "Testing Performance..."

# Response Time Test
RESPONSE_TIME=$(curl -w "%{time_total}" -s -o /dev/null $VAULT_ADDR/v1/sys/health)
if (( $(echo "$RESPONSE_TIME < 2.0" | bc -l) )); then
    success "Response Time Good ($RESPONSE_TIME seconds)"
else
    failure "Response Time Poor ($RESPONSE_TIME seconds)"
fi

# Resource Utilization
CPU_USAGE=$(top -bn1 | grep "Cpu(s)" | awk '{print $2}' | awk -F'%' '{print $1}')
MEMORY_USAGE=$(free | grep Mem | awk '{printf "%.1f", $3/$2 * 100.0}')

if (( $(echo "$CPU_USAGE < 80" | bc -l) )); then
    success "CPU Usage Normal ($CPU_USAGE%)"
else
    warn "CPU Usage High ($CPU_USAGE%)"
fi

if (( $(echo "$MEMORY_USAGE < 80" | bc -l) )); then
    success "Memory Usage Normal ($MEMORY_USAGE%)"
else
    warn "Memory Usage High ($MEMORY_USAGE%)"
fi

# Backup System Tests
log "Testing Backup System..."

# S3 Connectivity
if aws s3 ls s3://$BACKUP_BUCKET >/dev/null 2>&1; then
    success "S3 Backup Bucket Accessible"
else
    failure "S3 Backup Bucket Not Accessible"
fi

# Backup Script Exists
if [ -f "/opt/vault/bkp-script/backup-script.sh" ]; then
    success "Backup Script Exists"
    
    # Backup Script Executable
    if [ -x "/opt/vault/bkp-script/backup-script.sh" ]; then
        success "Backup Script Executable"
    else
        failure "Backup Script Not Executable"
    fi
else
    failure "Backup Script Missing"
fi

# Cron Jobs
if crontab -l | grep -q "backup-script.sh"; then
    success "Backup Cron Job Configured"
else
    failure "Backup Cron Job Missing"
fi

if crontab -l | grep -q "renew-cert.sh"; then
    success "Certificate Renewal Cron Job Configured"
else
    failure "Certificate Renewal Cron Job Missing"
fi

# Security Tests
log "Testing Security Configuration..."

# Firewall Rules
if iptables -L | grep -q "ACCEPT.*dpt:8200\|ACCEPT.*dpt:https\|ACCEPT.*dpt:http"; then
    success "Firewall Rules Configured"
else
    warn "Custom Firewall Rules Not Found (using Lightsail defaults)"
fi

# File Permissions
if [ "$(stat -c %a /etc/vault.d/vault.hcl)" = "640" ]; then
    success "Vault Config Permissions Correct"
else
    warn "Vault Config Permissions May Be Incorrect"
fi

if [ "$(stat -c %U:%G /opt/vault/data)" = "vault:vault" ]; then
    success "Vault Data Ownership Correct"
else
    failure "Vault Data Ownership Incorrect"
fi

# Configuration Tests
log "Testing Configuration..."

# Vault Configuration Syntax
if vault config -test /etc/vault.d/vault.hcl >/dev/null 2>&1; then
    success "Vault Configuration Valid"
else
    failure "Vault Configuration Invalid"
fi

# HAProxy Configuration Syntax
if haproxy -f /etc/haproxy/haproxy.cfg -c >/dev/null 2>&1; then
    success "HAProxy Configuration Valid"
else
    failure "HAProxy Configuration Invalid"
fi

# Log Files Tests
log "Testing Log Files..."

# Vault Logs
if [ -f "/opt/vault/logs/vault.log" ]; then
    success "Vault Log File Exists"
    
    # Check for recent log entries
    if find /opt/vault/logs/vault.log -mmin -10 | grep -q .; then
        success "Vault Logs Recent"
    else
        warn "Vault Logs May Be Stale"
    fi
else
    warn "Vault Log File Missing"
fi

# System Logs
if journalctl -u vault --since "10 minutes ago" | grep -q .; then
    success "System Logs Available"
else
    warn "No Recent System Log Entries"
fi

# Network Tests
log "Testing Network Configuration..."

# Port Accessibility
test_command "Port 443 Open" "nc -z $DOMAIN_NAME 443"
test_command "Port 80 Open" "nc -z $DOMAIN_NAME 80"

# Internal Port Check
test_command "Vault Port 8200 Internal" "nc -z localhost 8200"

# DNS Propagation Check
PUBLIC_IP=$(curl -s ifconfig.me)
RESOLVED_IP=$(dig +short $DOMAIN_NAME)

if [ "$RESOLVED_IP" = "$PUBLIC_IP" ]; then
    success "DNS Points to Correct IP"
else
    failure "DNS Mismatch (Resolved: $RESOLVED_IP, Actual: $PUBLIC_IP)"
fi

# Final Summary
log "================================================="
log "Validation Summary"
log "================================================="

if [ $TESTS_FAILED -eq 0 ]; then
    log "🎉 All tests passed! Migration appears successful."
    echo -e "${GREEN}Tests Passed: $TESTS_PASSED${NC}"
    echo -e "${GREEN}Tests Failed: $TESTS_FAILED${NC}"
    echo -e "${GREEN}Total Tests: $TESTS_TOTAL${NC}"
    
    log ""
    log "Next Steps:"
    log "1. Update monitoring dashboards"
    log "2. Notify stakeholders of successful migration"
    log "3. Schedule old server decommission"
    log "4. Update documentation"
else
    log "❌ Some tests failed. Please review and fix issues."
    echo -e "${GREEN}Tests Passed: $TESTS_PASSED${NC}"
    echo -e "${RED}Tests Failed: $TESTS_FAILED${NC}"
    echo -e "${BLUE}Total Tests: $TESTS_TOTAL${NC}"
    
    log ""
    log "Required Actions:"
    log "1. Review failed tests above"
    log "2. Fix configuration issues"
    log "3. Re-run validation script"
    log "4. Consider rollback if issues persist"
    
    exit 1
fi

# Create validation report
REPORT_FILE="/tmp/vault-migration-validation-$(date +%Y%m%d_%H%M%S).txt"
{
    echo "Vault Migration Validation Report"
    echo "================================="
    echo "Date: $(date)"
    echo "Vault Address: $VAULT_ADDR"
    echo "Domain: $DOMAIN_NAME"
    echo "Server: $(hostname)"
    echo "Public IP: $(curl -s ifconfig.me)"
    echo ""
    echo "Test Results:"
    echo "Tests Passed: $TESTS_PASSED"
    echo "Tests Failed: $TESTS_FAILED"
    echo "Total Tests: $TESTS_TOTAL"
    echo ""
    echo "System Information:"
    echo "$(uname -a)"
    echo ""
    echo "Vault Status:"
    vault status 2>/dev/null || echo "Vault status unavailable"
    echo ""
    echo "Service Status:"
    systemctl status vault haproxy --no-pager -l
} > "$REPORT_FILE"

log "Validation report saved to: $REPORT_FILE"