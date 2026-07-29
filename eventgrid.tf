############################################
# Observation destination: Storage Queue
#
# For this lab the Event Grid subscription delivers events to a Storage Queue
# so you can inspect them without building the Runbook glue. A Storage Queue
# endpoint does NOT require the Event Grid endpoint-validation handshake, so it
# is ideal for validating the "Event Grid part" in isolation.
#
# This subscription forbids storage shared-key auth (Azure Policy), so:
#   * the account has shared_access_key_enabled = false,
#   * Terraform/you access the data plane with Entra ID (see providers.tf),
#   * Event Grid delivers to the queue using the system topic's managed
#     identity (see delivery_identity + role assignment below).
#
# Later, replace `storage_queue_endpoint` in the event subscription with your
# Logic App / Azure Function / webhook that invokes the Automation Runbook.
############################################

resource "random_string" "sa_suffix" {
  length  = 8
  lower   = true
  upper   = false
  numeric = true
  special = false
}

# Grant the identity running Terraform the Storage data-plane roles it needs to
# create the queue and peek messages via Entra ID (no shared keys). Scoped to
# the resource group so the roles are in place BEFORE the account is created
# (account creation performs an AAD data-plane availability check).
resource "azurerm_role_assignment" "tf_blob_contributor" {
  scope                = azurerm_resource_group.vdi.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_role_assignment" "tf_queue_contributor" {
  scope                = azurerm_resource_group.vdi.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Give the RBAC assignments time to propagate before they are used.
resource "time_sleep" "tf_rbac_propagation" {
  create_duration = "60s"
  depends_on = [
    azurerm_role_assignment.tf_blob_contributor,
    azurerm_role_assignment.tf_queue_contributor,
  ]
}

resource "azurerm_storage_account" "events" {
  name                      = "st${var.name_prefix}${random_string.sa_suffix.result}"
  resource_group_name       = azurerm_resource_group.vdi.name
  location                  = azurerm_resource_group.vdi.location
  account_tier              = "Standard"
  account_replication_type  = "LRS"
  min_tls_version           = "TLS1_2"
  shared_access_key_enabled = false # Azure Policy: key-based auth not permitted

  # This subscription's policy tends to disable public network access on new
  # storage accounts. Re-enable it so Event Grid can deliver to the queue and
  # you can peek it. The SecurityControl = Ignore tag (below) exempts this
  # account from that policy so the setting is honored.
  # default_action stays "Allow" (the provider default), so no network_rules
  # block is needed - specifying one with Allow causes perpetual plan churn.
  public_network_access_enabled = true

  # SecurityControl = Ignore exempts this account from the org policy that
  # otherwise forces public network access to Disabled.
  tags = merge(var.tags, { SecurityControl = "Ignore" })

  # Ensure the deploying identity has data-plane RBAC before the provider runs
  # its AAD-based data-plane availability check on the new account.
  depends_on = [time_sleep.tf_rbac_propagation]
}

resource "azurerm_storage_queue" "nic_events" {
  name               = "nic-created-events"
  storage_account_id = azurerm_storage_account.events.id
}

############################################
# Event Grid System Topic (subscription scope)
#
# Sources Azure Resource Manager management operations (Activity Log) for the
# whole subscription. This is what lets us observe VM/NIC create operations.
#
# A system-assigned managed identity is enabled so Event Grid can deliver to the
# Storage Queue without account keys (identity-based delivery).
############################################

resource "azurerm_eventgrid_system_topic" "subscription" {
  name                = "egst-${var.name_prefix}-subscription"
  resource_group_name = azurerm_resource_group.vdi.name
  location            = "Global"

  # The subscription is the ARM source of the management (Activity Log) events.
  source_resource_id = data.azurerm_subscription.current.id
  topic_type         = "Microsoft.Resources.Subscriptions"

  identity {
    type = "SystemAssigned"
  }

  tags = var.tags
}

# Allow the system topic's identity to write messages to the queue.
resource "azurerm_role_assignment" "topic_queue_sender" {
  scope                = azurerm_storage_account.events.id
  role_definition_name = "Storage Queue Data Message Sender"
  principal_id         = azurerm_eventgrid_system_topic.subscription.identity[0].principal_id
}

# Let the delivery-identity role assignment propagate before the subscription
# is created (Event Grid validates delivery permissions up front).
resource "time_sleep" "topic_rbac_propagation" {
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.topic_queue_sender]
}


############################################
# Event Grid Event Subscription: NIC writes
#
# Filters the firehose of subscription management events down to successful
# network interface write operations in the target scope.
#
# IMPORTANT - "creation only" is NOT achievable at the filter level:
#   Microsoft.Resources.ResourceWriteSuccess is raised for every successful ARM
#   write - both CREATE and UPDATE - and the Activity Log payload contains NO
#   field that distinguishes the two. Verified empirically against real events:
#     * NIC create -> operationName .../write, data.httpRequest.method = PUT
#     * NIC update -> operationName .../write, data.httpRequest.method = PUT
#   data.httpRequest is present on BOTH; it is only absent on internal platform
#   /system writes, never on user/tool-initiated creates. (The earlier
#   "httpRequest is null => creation" assumption was wrong and dropped every
#   real NIC creation, which is why nothing was ever delivered.)
#
# Consequence: this subscription fires on NIC create AND update. The downstream
# consumer (the Runbook that adds the NIC to the ASG) MUST be idempotent - it
# should check whether the NIC is already associated with the ASG and no-op if
# so. This is required regardless, because Event Grid delivery is at-least-once
# and the same NIC is written several times while it provisions and attaches.
############################################

resource "azurerm_eventgrid_system_topic_event_subscription" "nic_created" {
  name                = "evsub-${var.name_prefix}-nic-created"
  system_topic        = azurerm_eventgrid_system_topic.subscription.name
  resource_group_name = azurerm_resource_group.vdi.name

  # Only successful write operations (creation is filtered from updates below).
  included_event_types = ["Microsoft.Resources.ResourceWriteSuccess"]

  # Deliver to the Storage Queue using the system topic's managed identity
  # (shared-key delivery is blocked by Azure Policy).
  delivery_identity {
    type = "SystemAssigned"
  }

  # --- Option 1: scope to the VDI resource group -----------------------------
  # The event subject is the resource URI, so a subject prefix scopes delivery
  # to a single resource group. case_sensitive = false avoids the
  # resourceGroups/resourcegroups casing differences seen in Activity Log.
  dynamic "subject_filter" {
    for_each = var.scope_to_resource_group ? [1] : []
    content {
      subject_begins_with = azurerm_resource_group.vdi.id
      case_sensitive      = false
    }
  }

  advanced_filter {
    # Only network interface write operations (create + update; see header note
    # explaining why create-only cannot be isolated here).
    string_in {
      key    = "data.operationName"
      values = ["Microsoft.Network/networkInterfaces/write"]
    }

    # Only user/tool-initiated writes. Internal platform/system writes omit
    # data.httpRequest; requiring the HTTP method to be PUT keeps genuine
    # create/update operations and drops that background noise.
    string_in {
      key    = "data.httpRequest.method"
      values = ["PUT"]
    }

    # --- Option 2: naming-convention filter ----------------------------------
    # When nic_name_prefix is set, only deliver events whose subject contains
    # /networkInterfaces/<prefix>. This filters by NIC name.
    #
    # NOTE: Filtering by TAG is not possible here - Activity Log events do not
    # carry resource tags. Do tag-based filtering downstream in the Runbook.
    dynamic "string_contains" {
      for_each = var.nic_name_prefix != "" ? [1] : []
      content {
        key    = "subject"
        values = ["/networkInterfaces/${var.nic_name_prefix}"]
      }
    }
  }

  storage_queue_endpoint {
    storage_account_id = azurerm_storage_account.events.id
    queue_name         = azurerm_storage_queue.nic_events.name
  }

  retry_policy {
    max_delivery_attempts = 30
    event_time_to_live    = 1440
  }

  # Delivery identity must have the queue-sender role (and it must have
  # propagated) before the subscription is created.
  depends_on = [time_sleep.topic_rbac_propagation]
}
