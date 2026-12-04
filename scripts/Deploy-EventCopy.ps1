#Requires -Version 7.2
[CmdletBinding()]
param([switch] $PublishOnly)
. (Join-Path $PSScriptRoot 'EventCopy.Common.ps1')

$deployment = Read-SqlRestoreDeployment
$deployment.storageResourceId = "/subscriptions/$($deployment.subscriptionId)/resourceGroups/$($deployment.resourceGroupName)/providers/Microsoft.Storage/storageAccounts/$($deployment.storageAccountName)"
$factoryUrl = "https://management.azure.com$($deployment.factoryResourceId)"
$factory = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', "${factoryUrl}?api-version=2018-06-01",
    '--subscription', $deployment.subscriptionId)
if ($factory.properties.ContainsKey('repoConfiguration') -and $factory.properties.repoConfiguration) {
    throw 'Publish generated assets through the collaboration branch for a Git-integrated factory.'
}
$server = Invoke-Az -Arguments @('sql', 'server', 'show', '--name', $deployment.sqlServerName,
    '--resource-group', $deployment.resourceGroupName, '--subscription', $deployment.subscriptionId)
if ($server.publicNetworkAccess -ne 'Disabled' -or -not $server.administrators.azureAdOnlyAuthentication) {
    throw 'The event copy demonstration requires the existing private, Entra-only SQL server.'
}
if (-not $PublishOnly) {
    $template = Join-Path $script:ProjectRoot '.local\event-copy.json'
    & az bicep build --file (Join-Path $script:ProjectRoot 'infra\event-copy.bicep') --outfile $template
    if ($LASTEXITCODE -ne 0) { throw 'Event copy Bicep compilation failed.' }
    $arguments = @('--name', 'event-file-copy-demo', '--resource-group', $deployment.resourceGroupName,
        '--subscription', $deployment.subscriptionId, '--template-file', $template,
        '--parameters', "sqlServerName=$($deployment.sqlServerName)", "location=$($deployment.sqlLocation)")
    & az deployment group what-if @arguments --result-format ResourceIdOnly --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'Event copy what-if failed.' }
    $result = Invoke-Az -Arguments (@('deployment', 'group', 'create', '--mode', 'Incremental') + $arguments)
    if ($result.properties.provisioningState -ne 'Succeeded') { throw 'Tracking database deployment failed.' }
}

$triggers = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', "$factoryUrl/triggers?api-version=2018-06-01",
    '--subscription', $deployment.subscriptionId)
$existing = @($triggers.value | Where-Object { $_.name -eq 'acc_OnBlobCreated' })
if ($existing.Count -eq 1 -and $existing[0].properties.runtimeState -eq 'Started') {
    Set-EventCopyTrigger -Deployment $deployment -Action stop
}
Publish-EventCopyAssets -Deployment $deployment

if (-not $PublishOnly) {
    $identity = Invoke-Az -Arguments @('ad', 'sp', 'show', '--id', $factory.identity.principalId)
    $admin = $server.administrators
    try {
        Set-SqlDemoAdministrator -Deployment $deployment -Login $deployment.factoryName -Sid $identity.appId -PrincipalType Application
        $run = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_InitializeFileTracking' `
            -Parameters @{ pFactoryClientId = $identity.appId } -TimeoutMinutes 20 -AllowFailure
        $run | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath (Join-Path $script:ProjectRoot '.local\file-tracking-initialization.json') -Encoding utf8NoBOM
        if ($run.status -ne 'Succeeded') { throw "Ledger initialization failed: $($run.runId). Trigger remains stopped." }
    }
    finally {
        Set-SqlDemoAdministrator -Deployment $deployment -Login $admin.login -Sid $admin.sid -PrincipalType $admin.principalType
        Write-Host 'Restored the original SQL administrator; factory has only table-scoped ledger data permissions.'
    }
}

$provider = Invoke-Az -Arguments @('provider', 'show', '--namespace', 'Microsoft.EventGrid', '--subscription', $deployment.subscriptionId)
if ($provider.registrationState -ne 'Registered') { throw 'Register Microsoft.EventGrid before activating the storage event trigger.' }
$deployment | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $script:ProjectRoot '.local\event-copy-deployment.json') -Encoding utf8NoBOM
$null = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_ReadFileTracking' -Parameters @{} -TimeoutMinutes 10
Set-EventCopyTrigger -Deployment $deployment -Action start
Write-Host 'Started acc_OnBlobCreated. Upload uniquely named files under landing/event-inbox/.'
Write-Host 'Copies appear under curated/event-copies/event-inbox/. Run acc_ReadFileTracking to inspect processing status.'
