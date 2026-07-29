############################################
# General
############################################

variable "location" {
  description = "Azure region for the lab resources. NICs and the ASG must be in the same region."
  type        = string
  default     = "West Europe"
}

variable "resource_group_name" {
  description = "Name of the resource group that holds the VDI sample infra AND the Event Grid resources. Also used as the event scope when scope_to_resource_group = true."
  type        = string
  default     = "rg-vdi-eventgrid-lab"
}

variable "name_prefix" {
  description = "Short prefix used to name lab resources."
  type        = string
  default     = "vdi"
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default = {
    environment = "lab"
    workload    = "vdi-eventgrid"
  }
}

############################################
# Networking / ASG
############################################

variable "vnet_address_space" {
  description = "Address space for the lab VNet."
  type        = list(string)
  default     = ["10.50.0.0/16"]
}

variable "subnet_address_prefix" {
  description = "Address prefix for the VDI subnet."
  type        = string
  default     = "10.50.1.0/24"
}

variable "asg_name" {
  description = "Name of the Application Security Group that new NICs should eventually be associated with (association itself is done by the downstream Runbook, out of scope here)."
  type        = string
  default     = "asg-vdi-desktops"
}

############################################
# Test VM (event source)
############################################

variable "admin_username" {
  description = "Admin username for the test Linux VM."
  type        = string
  default     = "azureadmin"
}

variable "admin_ssh_public_key" {
  description = "SSH public key (OpenSSH format) for the test Linux VM admin user. Provide your own key, e.g. contents of ~/.ssh/id_rsa.pub."
  type        = string
}

variable "vm_size" {
  description = "Size of the test VM used to generate a NIC-creation event."
  type        = string
  default     = "Standard_B1s"
}

############################################
# Event Grid filtering
############################################

variable "scope_to_resource_group" {
  description = "Option 1: when true, only NIC-write events within resource_group_name are delivered (subject_begins_with filter)."
  type        = bool
  default     = true
}

variable "nic_name_prefix" {
  description = "Option 2 (naming convention): if non-empty, only NICs whose name begins with this prefix are delivered. Leave empty to disable. NOTE: filtering by TAG is NOT possible at the Event Grid level - the Activity Log event payload does not include resource tags. Tag-based filtering must be done downstream (in the Runbook/Function)."
  type        = string
  default     = ""
}
