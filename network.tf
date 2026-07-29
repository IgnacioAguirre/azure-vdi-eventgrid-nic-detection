############################################
# Resource group (holds VDI sample infra + Event Grid)
############################################

resource "azurerm_resource_group" "vdi" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

############################################
# Networking
############################################

resource "azurerm_virtual_network" "vdi" {
  name                = "vnet-${var.name_prefix}"
  location            = azurerm_resource_group.vdi.location
  resource_group_name = azurerm_resource_group.vdi.name
  address_space       = var.vnet_address_space
  tags                = var.tags
}

resource "azurerm_subnet" "vdi" {
  name                 = "snet-${var.name_prefix}-desktops"
  resource_group_name  = azurerm_resource_group.vdi.name
  virtual_network_name = azurerm_virtual_network.vdi.name
  address_prefixes     = [var.subnet_address_prefix]
}

# Application Security Group that new VDI NICs should be associated with.
# Must live in the same region as the NICs. The actual NIC -> ASG association
# is performed by the downstream Runbook (out of scope for this lab).
resource "azurerm_application_security_group" "vdi" {
  name                = var.asg_name
  location            = azurerm_resource_group.vdi.location
  resource_group_name = azurerm_resource_group.vdi.name
  tags                = var.tags
}
