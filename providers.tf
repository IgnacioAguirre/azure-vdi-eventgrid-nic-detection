terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }
}

provider "azurerm" {
  features {}

  # This subscription enforces an Azure Policy that forbids storage account
  # shared-key (access key) authentication. Use Entra ID (AAD) for all Storage
  # data-plane operations (queue create, message peek, Event Grid delivery)
  # instead of account keys.
  storage_use_azuread = true
}

# Current subscription - used as the source scope for the Event Grid system topic
# (Activity Log / Azure Resource Manager management operations).
data "azurerm_subscription" "current" {}

# Identity running Terraform - granted Storage data-plane roles so it can create
# the queue and peek messages without shared keys.
data "azurerm_client_config" "current" {}
