#Requires -Version 7.2
. (Join-Path $PSScriptRoot 'SqlRestore.Common.ps1')

function Get-RegionalEventGridPrefixes {
    param([Parameter(Mandatory)][hashtable] $ServiceTags, [Parameter(Mandatory)][string] $Location)

    $eventGrid = @($ServiceTags.values | Where-Object { $_.name -eq 'AzureEventGrid' })
    $region = @($ServiceTags.values | Where-Object { $_.name -eq "AzureCloud.$Location" })
    if ($eventGrid.Count -ne 1 -or $region.Count -ne 1) {
        throw "Cannot uniquely resolve AzureEventGrid and AzureCloud.$Location service tags."
    }
    function ConvertTo-Ipv4Prefix {
        param([string] $Cidr)
        $parts = $Cidr.Split('/')
        if ($parts.Count -ne 2) { throw "Invalid service-tag IPv4 CIDR: $Cidr" }
        $length = [int]$parts[1]
        if ($length -lt 1 -or $length -gt 32) { throw "Unsafe service-tag IPv4 CIDR: $Cidr" }
        $bytes = [Net.IPAddress]::Parse($parts[0]).GetAddressBytes()
        if ($bytes.Length -ne 4) { throw "Expected an IPv4 service-tag CIDR: $Cidr" }
        $bits = ($bytes | ForEach-Object { [Convert]::ToString($_, 2).PadLeft(8, '0') }) -join ''
        @{ cidr = $Cidr; bits = $bits.Substring(0, $length) }
    }
    $serviceNetworks = @($eventGrid[0].properties.addressPrefixes | Where-Object { $_ -notmatch ':' } |
        ForEach-Object { ConvertTo-Ipv4Prefix -Cidr $_ })
    $regionNetworks = @($region[0].properties.addressPrefixes | Where-Object { $_ -notmatch ':' } |
        ForEach-Object { ConvertTo-Ipv4Prefix -Cidr $_ })
    $prefixes = @(
        foreach ($service in $serviceNetworks) {
            foreach ($network in $regionNetworks) {
                if ($service.bits.StartsWith($network.bits, [StringComparison]::Ordinal)) { $service.cidr }
                elseif ($network.bits.StartsWith($service.bits, [StringComparison]::Ordinal)) { $network.cidr }
            }
        }
    ) | Sort-Object -Unique
    if (@($prefixes).Count -eq 0) { throw "No regional Event Grid IPv4 prefixes found for $Location." }
    $prefixes
}

function Publish-EventCopyAssets {
    param([Parameter(Mandatory)][hashtable] $Deployment,
        [string] $OutputDirectory = (Join-Path $script:ProjectRoot '.local\event-copy-assets'))

    $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
    foreach ($asset in @(
        @{ kind = 'datasets'; folder = 'dataset'; name = 'acc_Binary' },
        @{ kind = 'pipelines'; folder = 'pipeline'; name = 'acc_InitializeFileTracking' },
        @{ kind = 'pipelines'; folder = 'pipeline'; name = 'acc_ReadFileTracking' },
        @{ kind = 'pipelines'; folder = 'pipeline'; name = 'acc_CopyNewBlob' },
        @{ kind = 'triggers'; folder = 'trigger'; name = 'acc_OnBlobCreated' }
    )) {
        $definition = Get-Content -Raw (Join-Path $script:ProjectRoot "adf\$($asset.folder)\$($asset.name).json") |
            ConvertFrom-Json -AsHashtable
        if ($asset.name -eq 'acc_CopyNewBlob') {
            $claim = $definition.properties.activities[0].typeProperties.scripts[0]
            $claim.text = Get-Content -Raw (Join-Path $script:ProjectRoot 'sql\claim-file.sql')
            @($claim.parameters | Where-Object { $_.name -eq 'StorageAccount' })[0].value = $Deployment.storageAccountName
            $branches = $definition.properties.activities[1].typeProperties.ifTrueActivities
            @($branches | Where-Object { $_.name -eq 'RecordCompleted' })[0].typeProperties.scripts[0].text =
                Get-Content -Raw (Join-Path $script:ProjectRoot 'sql\complete-file.sql')
            @($branches | Where-Object { $_.name -eq 'RecordCopyFailure' })[0].typeProperties.scripts[0].text =
                Get-Content -Raw (Join-Path $script:ProjectRoot 'sql\fail-file.sql')
        }
        elseif ($asset.name -eq 'acc_InitializeFileTracking') {
            $definition.properties.activities[0].typeProperties.scripts[0].text =
                Get-Content -Raw (Join-Path $script:ProjectRoot 'sql\initialize-file-tracking.sql')
        }
        elseif ($asset.kind -eq 'triggers') {
            $definition.properties.typeProperties.scope = $Deployment.storageResourceId
        }
        $file = Join-Path $OutputDirectory "$($asset.name).json"
        $definition | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $file -Encoding utf8NoBOM
        $response = Invoke-Az -Arguments @(
            'rest', '--method', 'put', '--subscription', $Deployment.subscriptionId,
            '--url', "https://management.azure.com$($Deployment.factoryResourceId)/$($asset.kind)/$($asset.name)?api-version=2018-06-01",
            '--body', "@$file"
        )
        if ($response.name -ne $asset.name) { throw "Publication failed for $($asset.name)." }
        Write-Host "Published $($asset.name)"
    }
}

function Set-EventCopyTrigger {
    param([Parameter(Mandatory)][hashtable] $Deployment, [ValidateSet('start', 'stop')][string] $Action)
    $url = "https://management.azure.com$($Deployment.factoryResourceId)/triggers/acc_OnBlobCreated"
    if ($Action -eq 'start') {
        $null = Invoke-Az -Arguments @('rest', '--method', 'post', '--url', "$url/subscribeToEvents?api-version=2018-06-01",
            '--subscription', $Deployment.subscriptionId)
        $subscriptionDeadline = [DateTimeOffset]::UtcNow.AddMinutes(5)
        do {
            $subscription = Invoke-Az -Arguments @('rest', '--method', 'post', '--url', "$url/getEventSubscriptionStatus?api-version=2018-06-01",
                '--subscription', $Deployment.subscriptionId)
            if ($subscription.status -eq 'Enabled') { break }
            if ([DateTimeOffset]::UtcNow -ge $subscriptionDeadline) {
                throw "Event subscription did not become Enabled. Actual status: $($subscription.status). Trigger was not started."
            }
            Write-Host "Waiting for storage event subscription: $($subscription.status)"
            Start-Sleep -Seconds 10
        } while ($true)
    }
    $null = Invoke-Az -Arguments @('rest', '--method', 'post', '--url', "$url/${Action}?api-version=2018-06-01",
        '--subscription', $Deployment.subscriptionId)
    $expected = if ($Action -eq 'start') { 'Started' } else { 'Stopped' }
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(5)
    do {
        $trigger = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', "${url}?api-version=2018-06-01",
            '--subscription', $Deployment.subscriptionId)
        if ($trigger.properties.runtimeState -eq $expected) { return }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw "Trigger did not reach $expected within five minutes." }
        Start-Sleep -Seconds 10
    } while ($true)
}
