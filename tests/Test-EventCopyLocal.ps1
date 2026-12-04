#Requires -Version 7.2
[CmdletBinding()]
param()
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\EventCopy.Common.ps1')
function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

$tags = @{ values = @(
    @{ name = 'AzureEventGrid'; properties = @{ addressPrefixes = @('10.1.0.0/16', '10.2.0.0/24', '10.2.0.0/24', '10.3.0.0/24', '2001:db8::/32') } },
    @{ name = 'AzureCloud.westus2'; properties = @{ addressPrefixes = @('10.1.0.0/24', '10.2.0.0/16', '2001:db8::/32') } }
) }
$prefixes = @(Get-RegionalEventGridPrefixes -ServiceTags $tags -Location 'westus2')
Assert-True (($prefixes -join ',') -ceq '10.1.0.0/24,10.2.0.0/24') 'Intersect both subnet containment directions; exclude other regions, IPv6 and duplicates.'
$missingRegionRejected = $false
try { $null = Get-RegionalEventGridPrefixes -ServiceTags $tags -Location 'missing' }
catch { $missingRegionRejected = $_.Exception.Message -like 'Cannot uniquely resolve*' }
Assert-True $missingRegionRejected 'Missing service tags must fail rather than allow global ranges.'
$tags.values[0].properties.addressPrefixes = @('0.0.0.0/0')
$unsafeRejected = $false
try { $null = Get-RegionalEventGridPrefixes -ServiceTags $tags -Location 'westus2' }
catch { $unsafeRejected = $_.Exception.Message -like 'Unsafe service-tag IPv4 CIDR*' }
Assert-True $unsafeRejected 'Refuse an all-networks service-tag prefix.'

$pipeline = Get-Content -Raw (Join-Path $script:ProjectRoot 'adf\pipeline\acc_CopyNewBlob.json') | ConvertFrom-Json -AsHashtable
foreach ($match in [regex]::Matches(($pipeline | ConvertTo-Json -Depth 100), 'pipeline\(\)\.parameters\.(\w+)')) {
    Assert-True ($pipeline.properties.parameters.ContainsKey($match.Groups[1].Value)) "Unbound event copy parameter: $match"
}
$decision = $pipeline.properties.activities[1]
$copy = @($decision.typeProperties.ifTrueActivities | Where-Object { $_.name -eq 'CopyFileBytes' })[0]
Assert-True ($copy.inputs[0].parameters.pContainer -ne $copy.outputs[0].parameters.pContainer) 'Copy must cross containers.'
Assert-True ($copy.typeProperties.source.storeSettings.deleteFilesAfterCompletion -eq $false) 'Source must not be deleted.'
Assert-True ($copy.typeProperties.validateDataConsistency -eq $true) 'Binary copy must verify data consistency.'
$completed = @($decision.typeProperties.ifTrueActivities | Where-Object { $_.name -eq 'RecordCompleted' })[0]
Assert-True ($completed.dependsOn[0].activity -eq 'CopyFileBytes' -and $completed.dependsOn[0].dependencyConditions[0] -eq 'Succeeded') 'Completion cannot be recorded before a successful copy.'
$failed = @($decision.typeProperties.ifTrueActivities | Where-Object { $_.name -eq 'RecordCopyFailure' })[0]
Assert-True ($failed.dependsOn[0].dependencyConditions[0] -eq 'Failed') 'A failed copy must become a retryable failure, not completion.'

& {
    $published = [Collections.Generic.List[hashtable]]::new()
    function Invoke-Az {
        param([string[]] $Arguments)
        $file = $Arguments[[Array]::IndexOf($Arguments, '--body') + 1].Substring(1)
        $definition = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json -AsHashtable
        $published.Add($definition)
        @{ name = $definition.name }
    }
    $folder = Join-Path $script:ProjectRoot ".local\event-publisher-test-$([guid]::NewGuid())"
    try {
        Publish-EventCopyAssets -Deployment @{
            storageAccountName = 'example'
            storageResourceId = '/subscriptions/example/resourceGroups/example/providers/Microsoft.Storage/storageAccounts/example'
            factoryResourceId = '/subscriptions/example/resourceGroups/example/providers/Microsoft.DataFactory/factories/example'
            subscriptionId = 'example'
        } -OutputDirectory $folder
        Assert-True ($published.Count -eq 5) 'Publish only the dataset, three pipelines, and event trigger.'
        $copy = @($published | Where-Object { $_.name -eq 'acc_CopyNewBlob' })[0]
        $claim = $copy.properties.activities[0].typeProperties.scripts[0]
        Assert-True ($claim.text -ceq (Get-Content -Raw (Join-Path $script:ProjectRoot 'sql\claim-file.sql'))) 'Publish the canonical atomic claim SQL exactly.'
        Assert-True (@($claim.parameters | Where-Object { $_.name -eq 'StorageAccount' })[0].value -eq 'example') 'File identity must bind to the deployed account, not a caller override.'
        $trigger = @($published | Where-Object { $_.name -eq 'acc_OnBlobCreated' })[0]
        Assert-True ($trigger.properties.typeProperties.blobPathBeginsWith -ceq '/landing/blobs/event-inbox/') 'Filter only the dedicated inbox, not the output.'
        Assert-True ($trigger.properties.pipelines[0].parameters.pFolderPath -ceq '@triggerBody().folderPath') 'Pass the actual event folder to each run.'
        Assert-True ($trigger.properties.pipelines[0].parameters.pFileName -ceq '@triggerBody().fileName') 'Pass the actual event filename to each run.'
    }
    finally {
        foreach ($name in @('acc_Binary', 'acc_InitializeFileTracking', 'acc_ReadFileTracking', 'acc_CopyNewBlob', 'acc_OnBlobCreated')) {
            $file = Join-Path $folder "$name.json"
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file }
        }
        if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder }
    }
}
& {
    $calls = [Collections.Generic.List[string]]::new()
    $states = [Collections.Generic.Queue[string]]::new()
    $states.Enqueue('Provisioning')
    $states.Enqueue('Enabled')
    function Start-Sleep { param([int] $Seconds) }
    function Invoke-Az {
        param([string[]] $Arguments)
        $method = $Arguments[[Array]::IndexOf($Arguments, '--method') + 1]
        $url = $Arguments[[Array]::IndexOf($Arguments, '--url') + 1]
        $action = if ($method -eq 'get') { 'read' } else { ($url.Split('?')[0] -split '/')[-1] }
        $calls.Add("$method $action")
        switch ($action) {
            'getEventSubscriptionStatus' { @{ status = $states.Dequeue() } }
            'read' { @{ properties = @{ runtimeState = 'Started' } } }
        }
    }
    Set-EventCopyTrigger -Deployment @{ factoryResourceId = '/example'; subscriptionId = 'example' } -Action start
    Assert-True (($calls -join ',') -ceq 'post subscribeToEvents,post getEventSubscriptionStatus,post getEventSubscriptionStatus,post start,get read') `
        'Subscribe and wait for Enabled using POST before starting the trigger; then verify Started.'
}
& az bicep build --file (Join-Path $script:ProjectRoot 'infra\event-copy.bicep') --outfile (Join-Path $script:ProjectRoot '.local\event-copy.json')
if ($LASTEXITCODE -ne 0) { throw 'Tracking database Bicep build failed.' }
& az bicep build --file (Join-Path $script:ProjectRoot 'infra\event-copy-network.bicep') --outfile (Join-Path $script:ProjectRoot '.local\event-copy-network.json')
if ($LASTEXITCODE -ne 0) { throw 'Regional Event Grid perimeter rule Bicep build failed.' }
Write-Host 'PASS: event copy bindings, source retention, completion/failure ordering, trigger mapping, canonical publication, and Bicep'
