#Requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $PerimeterName,
    [string] $PerimeterProfileName = 'demo-access',
    [switch] $Preview
)
. (Join-Path $PSScriptRoot 'EventCopy.Common.ps1')

$deployment = Read-Deployment
$storage = Invoke-Az -Arguments @('storage', 'account', 'show', '--name', $deployment.storageAccountName,
    '--resource-group', $deployment.resourceGroupName, '--subscription', $deployment.subscriptionId)
$perimeterId = "/subscriptions/$($deployment.subscriptionId)/resourceGroups/$($deployment.resourceGroupName)/providers/Microsoft.Network/networkSecurityPerimeters/$PerimeterName"
$associations = Invoke-Az -Arguments @('rest', '--method', 'get', '--url',
    "https://management.azure.com$perimeterId/resourceAssociations?api-version=2025-01-01", '--subscription', $deployment.subscriptionId)
if (@($associations.value | Where-Object {
    $_.properties.privateLinkResource.id -eq $storage.id -and
    $_.properties.profile.id -eq "$perimeterId/profiles/$PerimeterProfileName" -and $_.properties.accessMode -eq 'Enforced'
}).Count -ne 1) { throw 'Named perimeter/profile must already protect this storage account in Enforced mode.' }

$tags = Invoke-Az -Arguments @('network', 'list-service-tags', '--location', $storage.location,
    '--subscription', $deployment.subscriptionId)
$prefixes = @(Get-RegionalEventGridPrefixes -ServiceTags $tags -Location $storage.location)
if ($prefixes.Count -gt 100) { throw 'Regional service ranges exceed the single-rule limit. Review the network template before deploying.' }
$parameters = Join-Path $script:ProjectRoot '.local\event-copy-network.parameters.json'
@{ parameters = @{
    perimeterName = @{ value = $PerimeterName }
    profileName = @{ value = $PerimeterProfileName }
    storageLocation = @{ value = $storage.location }
    eventGridAddressPrefixes = @{ value = $prefixes }
} } | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $parameters -Encoding utf8NoBOM
$template = Join-Path $script:ProjectRoot '.local\event-copy-network.json'
& az bicep build --file (Join-Path $script:ProjectRoot 'infra\event-copy-network.bicep') --outfile $template
if ($LASTEXITCODE -ne 0) { throw 'Event Grid perimeter rule Bicep build failed.' }
$arguments = @('--name', 'event-file-copy-network', '--resource-group', $deployment.resourceGroupName,
    '--subscription', $deployment.subscriptionId, '--template-file', $template, '--parameters', "@$parameters")
& az deployment group what-if @arguments --result-format ResourceIdOnly --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Event Grid perimeter rule preview failed.' }
if ($Preview) { return }
$result = Invoke-Az -Arguments (@('deployment', 'group', 'create', '--mode', 'Incremental') + $arguments)
if ($result.properties.provisioningState -ne 'Succeeded') { throw 'Event Grid perimeter rule deployment failed.' }

$after = Invoke-Az -Arguments @('storage', 'account', 'show', '--name', $deployment.storageAccountName,
    '--resource-group', $deployment.resourceGroupName, '--subscription', $deployment.subscriptionId)
foreach ($field in @('publicNetworkAccess', 'allowSharedKeyAccess', 'allowBlobPublicAccess', 'networkRuleSet')) {
    if (($storage[$field] | ConvertTo-Json -Depth 15 -Compress) -cne ($after[$field] | ConvertTo-Json -Depth 15 -Compress)) {
        throw "Unexpected storage configuration change: $field. Investigate before continuing."
    }
}
Write-Host "Allowed $($prefixes.Count) regional Event Grid IPv4 ranges in eventgrid-$($storage.location)-setup; storage controls were not changed."
Write-Host 'Allow rule propagation, then rerun Deploy-EventCopy.ps1 -PublishOnly and verify actual BlobCreated delivery.'
