############################################
# Test VM + NIC (the event source)
#
# Creating this NIC raises a
# Microsoft.Resources.ResourceWriteSuccess event with
# operationName = Microsoft.Network/networkInterfaces/write,
# which the Event Grid subscription captures.
#
# The NIC is named so that it matches nic_name_prefix (when set), so the
# naming-convention filter can be validated end-to-end.
############################################

locals {
  # Ensure the test NIC name matches the naming-convention filter when one is set.
  nic_effective_prefix = var.nic_name_prefix != "" ? var.nic_name_prefix : "${var.name_prefix}-"
  test_nic_name        = "${local.nic_effective_prefix}nic-test01"
}

resource "azurerm_network_interface" "test" {
  name                = local.test_nic_name
  location            = azurerm_resource_group.vdi.location
  resource_group_name = azurerm_resource_group.vdi.name
  tags                = var.tags

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.vdi.id
    private_ip_address_allocation = "Dynamic"
  }

  # Make sure the Event Grid subscription exists BEFORE the NIC is created,
  # so the NIC-write event is actually captured on first apply.
  depends_on = [azurerm_eventgrid_system_topic_event_subscription.nic_created]
}

resource "azurerm_linux_virtual_machine" "test" {
  name                            = "${var.name_prefix}-vm-test01"
  location                        = azurerm_resource_group.vdi.location
  resource_group_name             = azurerm_resource_group.vdi.name
  size                            = var.vm_size
  admin_username                  = var.admin_username
  network_interface_ids           = [azurerm_network_interface.test.id]
  disable_password_authentication = true
  tags                            = var.tags

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.admin_ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  # A subscription policy auto-assigns a system-assigned managed identity to VMs
  # (e.g. for Azure Monitor Agent / guest configuration). Ignore that so it does
  # not show as perpetual drift.
  lifecycle {
    ignore_changes = [identity]
  }
}
