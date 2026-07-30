<#
.SYNOPSIS
    End-to-end test harness for the VDI Event Grid lab.

    Simulates a NIC-creation scenario, waits for Event Grid to deliver the
    resulting Activity Log events to the Storage Queue, and displays the
    captured events (decoded from base64) together with the delivery latency.

.DESCRIPTION
    Steps performed:
      1. Resolves the storage account / queue names from `terraform output`
         (falls back to the -StorageAccount / -QueueName parameters).
      2. (Optional) clears the queue so only this run's events are shown.
      3. Creates one or more NICs in the lab subnet.
      4. Polls the queue until every created NIC's event is captured or the
         timeout is reached.
      5. Prints a per-event detail view and a latency summary table.
      6. (Optional) deletes the NICs it created.

    Storage access uses Entra ID (--auth-mode login) because shared-key auth is
    disabled on the account by policy. You must be signed in with `az login` and
    hold the "Storage Queue Data Reader/Contributor" role on the account.

.EXAMPLE
    ./test-eventgrid.ps1
    Creates a single NIC and shows the captured event.

.EXAMPLE
    ./test-eventgrid.ps1 -Count 5 -ClearQueueFirst -Cleanup
    Creates 5 NICs, clears the queue first, and deletes the NICs afterwards.

.EXAMPLE
    ./test-eventgrid.ps1 -Tags @{ environment = 'vdi'; owner = 'ignacio' }
    Creates a NIC with tags (note: tags are NOT included in the event payload;
    this just proves the event still fires).
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-vdi-eventgrid-lab',
    [string]$VNetName      = 'vnet-vdi',
    [string]$SubnetName    = 'snet-vdi-desktops',

    # Leave blank to auto-resolve from `terraform output`.
    [string]$StorageAccount = '',
    [string]$QueueName      = '',

    [int]$Count            = 1,
    [string]$NamePrefix    = 'vdi-nic-sim',
    [hashtable]$Tags       = $null,

    [int]$TimeoutSeconds   = 120,
    [int]$PollIntervalSeconds = 3,

    [switch]$ClearQueueFirst,
    [switch]$Cleanup
)

$ErrorActionPreference = 'Stop'

function Write-Section($text) {
    Write-Host ''
    Write-Host "==== $text ====" -ForegroundColor Cyan
}

# --- 0. Preflight --------------------------------------------------------------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI ('az') not found on PATH."
}

# Resolve storage account / queue from terraform outputs when not supplied.
if (-not $StorageAccount -or -not $QueueName) {
    Write-Section 'Resolving storage account / queue from terraform output'
    try {
        $tf = terraform output -json 2>$null | ConvertFrom-Json
        if (-not $StorageAccount) { $StorageAccount = $tf.events_storage_account_name.value }
        if (-not $QueueName)      { $QueueName      = $tf.events_queue_name.value }
    } catch {
        throw "Could not read terraform outputs. Pass -StorageAccount and -QueueName explicitly. ($_)"
    }
}
Write-Host "Storage account : $StorageAccount"
Write-Host "Queue           : $QueueName"
Write-Host "Resource group  : $ResourceGroup"

# --- 1. Resolve subnet ---------------------------------------------------------
$subnetId = az network vnet subnet show -g $ResourceGroup --vnet-name $VNetName -n $SubnetName --query id -o tsv
if (-not $subnetId) { throw "Subnet '$SubnetName' not found in vnet '$VNetName'." }

# --- 2. Optionally clear the queue --------------------------------------------
if ($ClearQueueFirst) {
    Write-Section 'Clearing queue'
    az storage message clear --account-name $StorageAccount --queue-name $QueueName --auth-mode login 2>$null | Out-Null
    Write-Host 'Queue cleared.'
}

# --- 3. Create the NICs --------------------------------------------------------
Write-Section "Creating $Count NIC(s)"
$runStamp = Get-Date -Format 'MMddHHmmss'
$created  = @()   # ordered list of @{ Name; CreatedAt }

$tagArgs = @()
if ($Tags) { $tagArgs = @('--tags') + ($Tags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) }

for ($i = 1; $i -le $Count; $i++) {
    $name = "$NamePrefix-$runStamp-{0:D2}" -f $i
    $state = az network nic create -g $ResourceGroup -n $name --subnet $subnetId @tagArgs --query 'NewNIC.provisioningState' -o tsv
    $created += [pscustomobject]@{ Name = $name; CreatedAt = Get-Date; Captured = $false; EventTime = $null; InsertionTime = $null; CapturedAt = $null }
    Write-Host ("  [{0}/{1}] {2} -> {3}" -f $i, $Count, $name, $state) -ForegroundColor Green
}

# --- 4. Poll the queue for the events -----------------------------------------
Write-Section 'Waiting for events'
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$events   = @{}   # subject-suffix (nic name) -> decoded event object

while ((Get-Date) -lt $deadline -and ($created | Where-Object { -not $_.Captured }).Count -gt 0) {
    $msgs = az storage message peek --account-name $StorageAccount --queue-name $QueueName --num-messages 32 --auth-mode login -o json 2>$null | ConvertFrom-Json
    foreach ($m in $msgs) {
        try {
            $decoded = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($m.content))
        } catch {
            $decoded = $m.content   # already plain JSON
        }
        $evt = $decoded | ConvertFrom-Json
        $nicName = ($evt.subject -split '/')[-1]
        if (-not $events.ContainsKey($nicName)) { $events[$nicName] = $evt }

        $row = $created | Where-Object { $_.Name -eq $nicName -and -not $_.Captured } | Select-Object -First 1
        if ($row) {
            $row.Captured      = $true
            $row.EventTime     = [datetime]$evt.eventTime        # when the operation happened (Activity Log)
            $row.InsertionTime = [datetime]$m.insertionTime      # when Event Grid wrote it to the queue
            $row.CapturedAt    = Get-Date                        # when this script peeked it (poll-dependent)
            Write-Host ("  captured: {0}" -f $nicName) -ForegroundColor Yellow
        }
    }
    if (($created | Where-Object { -not $_.Captured }).Count -gt 0) { Start-Sleep -Seconds $PollIntervalSeconds }
}

# --- 5. Display captured events -----------------------------------------------
Write-Section 'Captured events (detail)'
if ($events.Count -eq 0) {
    Write-Host 'No events captured.' -ForegroundColor Red
} else {
    foreach ($nicName in ($created | ForEach-Object Name)) {
        if (-not $events.ContainsKey($nicName)) { continue }
        $e = $events[$nicName]
        Write-Host ''
        Write-Host "-- $nicName" -ForegroundColor White
        [pscustomobject]@{
            eventType      = $e.eventType
            eventTimeUtc   = ([datetime]$e.eventTime).ToUniversalTime().ToString('u')
            operationName  = $e.data.operationName
            method         = $e.data.httpRequest.method
            status         = $e.data.status
            caller         = $e.data.claims.name
            resourceUri    = $e.data.resourceUri
        } | Format-List
    }
}

# --- 6. Latency summary --------------------------------------------------------
# EventGridSec = insertionTime - eventTime: the poll-independent time for Event
#   Grid to ingest the operation and write it to the queue (dominated by the
#   Activity Log -> Event Grid ingestion leg). This is the number to look at if
#   you care about Event Grid pickup speed.
# EndToEndSec  = peek - nic create return: includes this script's poll interval
#   and is only an upper-bound wall-clock reference.
Write-Section 'Latency summary'
$summary = $created | ForEach-Object {
    [pscustomobject]@{
        NIC          = $_.Name
        Captured     = $_.Captured
        EventGridSec = if ($_.Captured -and $_.InsertionTime -and $_.EventTime) {
            [math]::Round(($_.InsertionTime.ToUniversalTime() - $_.EventTime.ToUniversalTime()).TotalSeconds, 1)
        } else { $null }
        EndToEndSec  = if ($_.Captured) { [math]::Round(($_.CapturedAt - $_.CreatedAt).TotalSeconds, 1) } else { $null }
    }
}
$summary | Format-Table -AutoSize

$eg = $summary | Where-Object { $null -ne $_.EventGridSec } | Select-Object -ExpandProperty EventGridSec
if ($eg) {
    $stats = $eg | Measure-Object -Minimum -Maximum -Average
    Write-Host ("Event Grid ingestion (eventTime -> queue): captured {0}/{1}  |  min={2:N1}s  max={3:N1}s  avg={4:N1}s" -f `
        $eg.Count, $created.Count, $stats.Minimum, $stats.Maximum, $stats.Average) -ForegroundColor Cyan
} else {
    Write-Host "No events captured within ${TimeoutSeconds}s." -ForegroundColor Red
}

# --- 7. Optional cleanup -------------------------------------------------------
if ($Cleanup) {
    Write-Section 'Cleanup'
    foreach ($row in $created) {
        az network nic delete -g $ResourceGroup -n $row.Name 2>$null
        Write-Host "  deleted $($row.Name)"
    }
    az storage message clear --account-name $StorageAccount --queue-name $QueueName --auth-mode login 2>$null | Out-Null
    Write-Host 'Queue cleared.'
} else {
    Write-Host ''
    Write-Host "Tip: re-run with -Cleanup to delete the $Count NIC(s) created by this run." -ForegroundColor DarkGray
}
