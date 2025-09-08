# Vault Migration Makefile
# Provides convenient commands for Vault migration process

.DEFAULT_GOAL := help
SHELL := /bin/bash

# Variables
TERRAFORM_DIR := terraform
SCRIPTS_DIR := scripts
DOMAIN_NAME ?= devops-vault.firewires.net
BACKUP_BUCKET ?= vault-backups-prod-firewires

# Colors
GREEN := \033[0;32m
YELLOW := \033[1;33m
RED := \033[0;31m
NC := \033[0m # No Color

.PHONY: help init plan apply destroy backup restore configure validate clean

## Help
help: ## Show this help message
	@echo "Vault Migration Commands"
	@echo "======================="
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

## Terraform Commands
init: ## Initialize Terraform
	@echo -e "$(GREEN)Initializing Terraform...$(NC)"
	cd $(TERRAFORM_DIR) && terraform init

plan: ## Plan Terraform deployment
	@echo -e "$(GREEN)Planning Terraform deployment...$(NC)"
	cd $(TERRAFORM_DIR) && terraform plan

apply: ## Apply Terraform configuration
	@echo -e "$(GREEN)Applying Terraform configuration...$(NC)"
	cd $(TERRAFORM_DIR) && terraform apply -auto-approve

destroy: ## Destroy Terraform infrastructure
	@echo -e "$(RED)Destroying Terraform infrastructure...$(NC)"
	@read -p "Are you sure you want to destroy the infrastructure? (yes/no): " confirm; \
	if [ "$$confirm" = "yes" ]; then \
		cd $(TERRAFORM_DIR) && terraform destroy; \
	else \
		echo "Destruction cancelled."; \
	fi

output: ## Show Terraform outputs
	@echo -e "$(GREEN)Terraform outputs:$(NC)"
	cd $(TERRAFORM_DIR) && terraform output

## Migration Commands
backup: ## Create backup of current Vault server
	@echo -e "$(GREEN)Creating Vault backup...$(NC)"
	chmod +x $(SCRIPTS_DIR)/backup-current-vault.sh
	$(SCRIPTS_DIR)/backup-current-vault.sh

restore: ## Restore Vault from backup (requires BACKUP_FILE variable)
	@if [ -z "$(BACKUP_FILE)" ]; then \
		echo -e "$(RED)Error: BACKUP_FILE variable is required$(NC)"; \
		echo "Usage: make restore BACKUP_FILE=/path/to/backup.tar.gz"; \
		exit 1; \
	fi
	@echo -e "$(GREEN)Restoring Vault from backup...$(NC)"
	chmod +x $(SCRIPTS_DIR)/restore-vault.sh
	$(SCRIPTS_DIR)/restore-vault.sh $(BACKUP_FILE) $(DOMAIN_NAME)

configure: ## Configure new Vault server
	@echo -e "$(GREEN)Configuring new Vault server...$(NC)"
	chmod +x $(SCRIPTS_DIR)/configure-new-vault.sh
	$(SCRIPTS_DIR)/configure-new-vault.sh $(DOMAIN_NAME) $(BACKUP_BUCKET)

validate: ## Validate migrated Vault server
	@echo -e "$(GREEN)Validating Vault migration...$(NC)"
	chmod +x $(SCRIPTS_DIR)/validate-migration.sh
	$(SCRIPTS_DIR)/validate-migration.sh https://$(DOMAIN_NAME) $(DOMAIN_NAME) $(BACKUP_BUCKET)

## Utility Commands
ssh: ## SSH into the Vault server
	@echo -e "$(GREEN)Connecting to Vault server...$(NC)"
	@PUBLIC_IP=$$(cd $(TERRAFORM_DIR) && terraform output -raw public_ip 2>/dev/null || echo ""); \
	if [ -z "$$PUBLIC_IP" ]; then \
		echo -e "$(RED)Error: Could not get public IP from Terraform$(NC)"; \
		echo "Make sure Terraform has been applied successfully"; \
		exit 1; \
	fi; \
	ssh -i ~/.ssh/vault-prod ubuntu@$$PUBLIC_IP

logs: ## View Vault logs
	@echo -e "$(GREEN)Viewing Vault logs...$(NC)"
	@PUBLIC_IP=$$(cd $(TERRAFORM_DIR) && terraform output -raw public_ip 2>/dev/null || echo ""); \
	if [ -z "$$PUBLIC_IP" ]; then \
		echo -e "$(RED)Error: Could not get public IP from Terraform$(NC)"; \
		exit 1; \
	fi; \
	ssh -i ~/.ssh/vault-prod ubuntu@$$PUBLIC_IP "sudo journalctl -u vault -f"

status: ## Check Vault and HAProxy status
	@echo -e "$(GREEN)Checking service status...$(NC)"
	@PUBLIC_IP=$$(cd $(TERRAFORM_DIR) && terraform output -raw public_ip 2>/dev/null || echo ""); \
	if [ -z "$$PUBLIC_IP" ]; then \
		echo -e "$(RED)Error: Could not get public IP from Terraform$(NC)"; \
		exit 1; \
	fi; \
	ssh -i ~/.ssh/vault-prod ubuntu@$$PUBLIC_IP "\
		echo '=== Vault Status ==='; \
		export VAULT_ADDR=http://127.0.0.1:8200; \
		vault status 2>/dev/null || echo 'Vault not accessible'; \
		echo ''; \
		echo '=== Service Status ==='; \
		sudo systemctl status vault haproxy --no-pager -l"

health: ## Check Vault health endpoint
	@echo -e "$(GREEN)Checking Vault health...$(NC)"
	curl -s https://$(DOMAIN_NAME)/v1/sys/health | jq . || \
	curl -s http://$(DOMAIN_NAME):8200/v1/sys/health | jq .

## Setup Commands
setup-keys: ## Generate SSH key pair for Vault server
	@echo -e "$(GREEN)Generating SSH key pair...$(NC)"
	@if [ ! -f ~/.ssh/vault-prod ]; then \
		ssh-keygen -t rsa -b 4096 -f ~/.ssh/vault-prod -C "vault-prod-server" -N ""; \
		chmod 600 ~/.ssh/vault-prod; \
		chmod 644 ~/.ssh/vault-prod.pub; \
		echo -e "$(GREEN)SSH key pair generated at ~/.ssh/vault-prod$(NC)"; \
	else \
		echo -e "$(YELLOW)SSH key pair already exists at ~/.ssh/vault-prod$(NC)"; \
	fi

setup-config: ## Copy terraform.tfvars.example to terraform.tfvars
	@echo -e "$(GREEN)Setting up Terraform configuration...$(NC)"
	@if [ ! -f $(TERRAFORM_DIR)/terraform.tfvars ]; then \
		cp $(TERRAFORM_DIR)/terraform.tfvars.example $(TERRAFORM_DIR)/terraform.tfvars; \
		echo -e "$(GREEN)Configuration file created at $(TERRAFORM_DIR)/terraform.tfvars$(NC)"; \
		echo -e "$(YELLOW)Please edit the file with your specific values$(NC)"; \
	else \
		echo -e "$(YELLOW)Configuration file already exists at $(TERRAFORM_DIR)/terraform.tfvars$(NC)"; \
	fi

setup: setup-keys setup-config ## Complete initial setup (generate keys and config)
	@echo -e "$(GREEN)Initial setup completed!$(NC)"
	@echo -e "$(YELLOW)Next steps:$(NC)"
	@echo "1. Edit $(TERRAFORM_DIR)/terraform.tfvars with your values"
	@echo "2. Run 'make init' to initialize Terraform"
	@echo "3. Run 'make plan' to review the deployment plan"
	@echo "4. Run 'make apply' to deploy the infrastructure"

## Migration Workflow Commands
pre-migration: setup-keys setup-config init plan ## Complete pre-migration setup
	@echo -e "$(GREEN)Pre-migration setup completed!$(NC)"
	@echo -e "$(YELLOW)Review the Terraform plan above, then run 'make apply' to deploy$(NC)"

full-migration: apply configure ## Deploy infrastructure and configure Vault
	@echo -e "$(GREEN)Infrastructure deployed and Vault configured!$(NC)"
	@echo -e "$(YELLOW)Next steps:$(NC)"
	@echo "1. Create backup of old server: make backup"
	@echo "2. Transfer backup to new server"
	@echo "3. Restore backup: make restore BACKUP_FILE=/path/to/backup.tar.gz"
	@echo "4. Update DNS records to point to new server"
	@echo "5. Validate migration: make validate"

post-migration: validate ## Run post-migration validation and cleanup
	@echo -e "$(GREEN)Post-migration validation completed!$(NC)"
	@echo -e "$(YELLOW)Migration checklist:$(NC)"
	@echo "□ DNS records updated"
	@echo "□ SSL certificates working"
	@echo "□ All applications tested"
	@echo "□ Monitoring updated"
	@echo "□ Documentation updated"
	@echo "□ Old server scheduled for decommission"

## Cleanup Commands
clean: ## Clean up temporary files
	@echo -e "$(GREEN)Cleaning up temporary files...$(NC)"
	find . -name "*.log" -delete 2>/dev/null || true
	find . -name "*.tmp" -delete 2>/dev/null || true
	find /tmp -name "vault-*" -type f -delete 2>/dev/null || true

clean-terraform: ## Clean Terraform cache and state backup files
	@echo -e "$(GREEN)Cleaning Terraform cache...$(NC)"
	rm -rf $(TERRAFORM_DIR)/.terraform
	rm -f $(TERRAFORM_DIR)/.terraform.lock.hcl
	find $(TERRAFORM_DIR) -name "*.tfstate.backup" -delete

## Information Commands
info: ## Display current configuration information
	@echo -e "$(GREEN)Current Configuration:$(NC)"
	@echo "Domain Name: $(DOMAIN_NAME)"
	@echo "Backup Bucket: $(BACKUP_BUCKET)"
	@echo "Terraform Directory: $(TERRAFORM_DIR)"
	@echo "Scripts Directory: $(SCRIPTS_DIR)"
	@echo ""
	@if [ -f $(TERRAFORM_DIR)/terraform.tfvars ]; then \
		echo -e "$(GREEN)Terraform Variables:$(NC)"; \
		cat $(TERRAFORM_DIR)/terraform.tfvars; \
	else \
		echo -e "$(YELLOW)Terraform variables file not found$(NC)"; \
	fi

version: ## Display version information
	@echo -e "$(GREEN)Version Information:$(NC)"
	@echo "Terraform: $$(terraform version | head -1)"
	@echo "AWS CLI: $$(aws --version)"
	@echo "Vault: $$(vault version | head -1 2>/dev/null || echo 'Not installed')"