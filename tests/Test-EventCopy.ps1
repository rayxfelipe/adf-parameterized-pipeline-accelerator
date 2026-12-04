#Requires -Version 7.2
[CmdletBinding()]
param([switch] $ManualOnly)
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\EventCopy.Common.ps1')
$deployment = Get-Content -Raw (Join-Path $script:ProjectRoot '.local\event-copy-deployment.json') | ConvertFrom-Json -AsHashtable
$factoryUrl = "https://management.azure.com$($deployment.factoryResourceId)"
$testId = [guid]::NewGuid().ToString('N').Substring(0, 10)
$folder = "event-inbox/test-$testId"
$started = [DateTimeOffset]::UtcNow
$evidence = [Collections.Generic.List[object]]::new()
$temporaryPipelines = [Collections.Generic.List[string]]::new()
$temporaryFiles = [Collections.Generic.List[string]]::new()

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}
function Publish-TestPipeline {
    param([hashtable] $Definition)
    $file = Join-Path $script:ProjectRoot ".local\$($Definition.name).json"
    $temporaryFiles.Add($file)
    $Definition | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $file -Encoding utf8NoBOM
    $null = Invoke-Az -Arguments @('rest', '--method', 'put', '--url',
        "$factoryUrl/pipelines/$($Definition.name)?api-version=2018-06-01", '--body', "@$file", '--subscription', $deployment.subscriptionId)
    $temporaryPipelines.Add($Definition.name)
    $Definition.name
}
function Read-Ledger {
    param([string] $SourcePath)
    $run = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_ReadFileTracking' -Parameters @{ pSourcePath = $SourcePath }
    $evidence.Add($run)
    @($run.activities | Where-Object { $_.activityName -eq 'ReadTracking' -and $_.status -eq 'Succeeded' })[0].output.resultSets[0].rows
}
function Get-TestRuns {
    $file = Join-Path $script:ProjectRoot ".local\event-query-$testId.json"
    try {
        $body = @{
            lastUpdatedAfter = $started.AddMinutes(-1).ToString('o')
            lastUpdatedBefore = [DateTimeOffset]::UtcNow.AddMinutes(5).ToString('o')
            filters = @(@{ operand = 'PipelineName'; operator = 'Equals'; values = @('acc_CopyNewBlob') })
        }
        do {
            $body | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8NoBOM
            $page = Invoke-Az -Arguments @('rest', '--method', 'post', '--url', "$factoryUrl/queryPipelineRuns?api-version=2018-06-01",
                '--body', "@$file", '--subscription', $deployment.subscriptionId)
            foreach ($run in $page.value) {
                if ($run.parameters.pFolderPath.StartsWith("landing/$folder", [StringComparison]::Ordinal)) { $run }
            }
            $token = if ($page.ContainsKey('continuationToken')) { $page.continuationToken } else { $null }
            if ($token) { $body.continuationToken = $token }
        } while ($token)
    }
    finally { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
}
function Test-CopyResult {
    param([hashtable] $Run)
    $copies = @($Run.activities | Where-Object { $_.activityName -eq 'CopyFileBytes' -and $_.status -eq 'Succeeded' })
    Assert-True ($copies.Count -eq 1) "Run $($Run.runId) must copy exactly one file."
    Assert-True ($copies[0].output.filesRead -eq 1 -and $copies[0].output.filesWritten -eq 1) 'Copy metrics must report exactly one input and output file.'
    Assert-True ($copies[0].output.dataConsistencyVerification.VerificationResult -eq 'Verified') 'Copy must verify data consistency, not just report successful activity execution.'
    Assert-True (@($Run.activities | Where-Object { $_.activityName -eq 'RecordCompleted' -and $_.status -eq 'Succeeded' }).Count -eq 1) 'Successful copy must be durably recorded.'
}
function Get-ChildResults {
    param([hashtable] $Parent)
    foreach ($activity in $Parent.activities | Where-Object { $_.activityName -eq 'RunFile' -and $_.status -eq 'Succeeded' }) {
        $id = $activity.output.pipelineRunId
        $run = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', "$factoryUrl/pipelineruns/${id}?api-version=2018-06-01",
            '--subscription', $deployment.subscriptionId)
        $run.activities = @(Get-AdfActivityRuns -Deployment $deployment -RunId $id)
        $evidence.Add($run)
        $run
    }
}

try {
    $trigger = Invoke-Az -Arguments @('rest', '--method', 'get', '--url', "$factoryUrl/triggers/acc_OnBlobCreated?api-version=2018-06-01",
        '--subscription', $deployment.subscriptionId)
    if (-not $ManualOnly) {
        Assert-True ($trigger.properties.runtimeState -eq 'Started') 'Storage trigger must be active.'
    }
    else { Write-Warning 'ManualOnly: testing copy/tracking, NOT automatic storage-event delivery.' }
    $controller = Publish-TestPipeline @{
        name = "acc_TestConcurrentFiles_$testId"
        properties = @{
            parameters = @{ pJobs = @{ type = 'Array' } }
            activities = @(@{
                name = 'ConcurrentFiles'; type = 'ForEach'
                typeProperties = @{
                    items = @{ type = 'Expression'; value = '@pipeline().parameters.pJobs' }; isSequential = $false; batchCount = 5
                    activities = @(@{
                        name = 'RunFile'; type = 'ExecutePipeline'
                        typeProperties = @{
                            pipeline = @{ referenceName = 'acc_CopyNewBlob'; type = 'PipelineReference' }; waitOnCompletion = $true
                            parameters = @{
                                pFolderPath = @{ type = 'Expression'; value = '@item().folder' }
                                pFileName = @{ type = 'Expression'; value = '@item().file' }
                            }
                        }
                    })
                }
            })
        }
    }
    $metadataActivities = @(
        foreach ($container in @('landing', 'curated')) {
            @{
                name = "Read_$container"; type = 'GetMetadata'
                typeProperties = @{
                    dataset = @{
                        referenceName = 'acc_Binary'; type = 'DatasetReference'
                        parameters = @{
                            pContainer = $container
                            pFolder = @{ type = 'Expression'; value = if ($container -eq 'landing') { '@pipeline().parameters.pFolder' } else { "@concat('event-copies/',pipeline().parameters.pFolder)" } }
                            pFile = @{ type = 'Expression'; value = '@pipeline().parameters.pFile' }
                        }
                    }
                    fieldList = @('size', 'contentMD5', 'lastModified')
                    storeSettings = @{ type = 'AzureBlobStorageReadSettings' }
                }
            }
        }
    )
    $metadata = Publish-TestPipeline @{
        name = "acc_TestFileMetadata_$testId"
        properties = @{ parameters = @{ pFolder = @{ type = 'String' }; pFile = @{ type = 'String' } }; activities = $metadataActivities }
    }
    $files = @(
        @{ subfolder = 'a'; file = 'same.csv'; content = "id,value`r`n1,alpha`r`n" },
        @{ subfolder = 'b'; file = 'same.csv'; content = "id,value`n2,beta`n" },
        @{ subfolder = 'a'; file = 'Case.json'; content = '{"id":3,"label":"Case-sensitive file"}' },
        @{ subfolder = 'a'; file = 'case.json'; content = '{"id":4,"label":"different case"}' },
        @{ subfolder = 'nested'; file = "quoted'file.txt"; content = "Unicode: $([char]0x03a9) / preserve bytes`n" }
    )
    $samples = @($files | ForEach-Object { @{ blobName = "$folder/$($_.subfolder)/$($_.file)"; content = $_.content } })
    $upload = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_SeedSamples' `
        -Parameters @{ pBlobServiceUrl = $deployment.blobServiceUrl; pSamples = $samples }
    $evidence.Add($upload)
    if ($ManualOnly) {
        $batch = Invoke-AdfPipeline -Deployment $deployment -PipelineName $controller -Parameters @{
            pJobs = @($files | ForEach-Object { @{ folder = "landing/$folder/$($_.subfolder)"; file = $_.file } })
        }
        $evidence.Add($batch)
    }
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(20)
    do {
        $runs = @(Get-TestRuns)
        if (@($runs | Where-Object { $_.status -eq 'Failed' }).Count -gt 0) {
            $runs | ConvertTo-Json -Depth 20 | Write-Host
            throw 'An automatically triggered per-file copy failed.'
        }
        $successful = @($runs | Where-Object { $_.status -eq 'Succeeded' -and ($ManualOnly -or $_.invokedBy.name -eq 'acc_OnBlobCreated') })
        $allFound = $true
        foreach ($file in $files) {
            if (@($successful | Where-Object { $_.parameters.pFolderPath -ceq "landing/$folder/$($file.subfolder)" -and $_.parameters.pFileName -ceq $file.file }).Count -eq 0) { $allFound = $false }
        }
        if ($allFound -and @($runs | Where-Object { $_.status -in @('Queued', 'InProgress') }).Count -eq 0) { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'Timed out waiting for all BlobCreated-triggered copies. Inspect event subscription and ADF Monitor.' }
        Write-Host "Waiting for per-file events: $($successful.Count) successful runs..."
        Start-Sleep -Seconds 15
    } while ($true)
    foreach ($file in $files) {
        $copyRuns = @(
            foreach ($candidate in $successful | Where-Object { $_.parameters.pFolderPath -ceq "landing/$folder/$($file.subfolder)" -and $_.parameters.pFileName -ceq $file.file }) {
                $candidate.activities = @(Get-AdfActivityRuns -Deployment $deployment -RunId $candidate.runId)
                if (@($candidate.activities | Where-Object { $_.activityName -eq 'CopyFileBytes' -and $_.status -eq 'Succeeded' }).Count -eq 1) { $candidate }
            }
        )
        Assert-True ($copyRuns.Count -eq 1) 'Exactly one run must actually copy each distinct file, despite duplicate events.'
        $run = $copyRuns[0]
        $evidence.Add($run)
        Test-CopyResult -Run $run
        $row = @(Read-Ledger -SourcePath "landing/$folder/$($file.subfolder)/$($file.file)")
        Assert-True ($row.Count -eq 1 -and $row[0].Status -eq 'Completed' -and $row[0].AttemptCount -eq 1) 'Each distinct path must have exactly one completed claim.'
        $check = Invoke-AdfPipeline -Deployment $deployment -PipelineName $metadata `
            -Parameters @{ pFolder = "$folder/$($file.subfolder)"; pFile = $file.file }
        $evidence.Add($check)
        $source = @($check.activities | Where-Object { $_.activityName -eq 'Read_landing' })[0].output
        $sink = @($check.activities | Where-Object { $_.activityName -eq 'Read_curated' })[0].output
        $bytes = [Text.Encoding]::UTF8.GetBytes($file.content)
        $md5 = [Convert]::ToBase64String([Security.Cryptography.MD5]::HashData($bytes))
        Assert-True ($source.size -eq $bytes.Length -and $sink.size -eq $bytes.Length -and $sink.contentMD5 -eq $md5) 'Original must remain; copied file must have the exact expected byte length and MD5.'
    }
    $dispatch = if ($ManualOnly) { 'manual concurrent' } else { 'storage-event-triggered' }
    Write-Host "PASS: individual $dispatch copies; nested/same-name/case-sensitive paths, quoted filenames, UTF-8 bytes, and source retention verified."

    $target = $files[0]
    $duplicates = Invoke-AdfPipeline -Deployment $deployment -PipelineName $controller -Parameters @{
        pJobs = @((1..5) | ForEach-Object { @{ folder = "landing/$folder/$($target.subfolder)"; file = $target.file } })
    }
    $children = @(Get-ChildResults -Parent $duplicates)
    Assert-True ($children.Count -eq 5) 'Launch five concurrent duplicate pipeline runs.'
    foreach ($child in $children) {
        Assert-True (@($child.activities | Where-Object { $_.activityName -eq 'CopyFileBytes' }).Count -eq 0) 'Completed file redeliveries must not copy again.'
        $skip = @($child.activities | Where-Object { $_.activityName -eq 'SkipDuplicate' })[0]
        Assert-True ($skip.output.value -eq 'AlreadyCompleted') 'Duplicate outcome must explicitly say AlreadyCompleted.'
    }
    Write-Host 'PASS: five concurrent redeliveries of a completed file skip copying.'

    $raceFolder = "landing/$folder/race"
    $raceFile = 'not-present-yet.txt'
    $race = Invoke-AdfPipeline -Deployment $deployment -PipelineName $controller -AllowFailure -Parameters @{
        pJobs = @((1..5) | ForEach-Object { @{ folder = $raceFolder; file = $raceFile } })
    }
    $evidence.Add($race)
    $row = @(Read-Ledger -SourcePath "$raceFolder/$raceFile")
    Assert-True ($race.status -eq 'Failed' -and $row.Count -eq 1 -and $row[0].Status -eq 'Failed') 'A missing-file race must explicitly fail and persist Failed, never Completed.'
    Assert-True ($row[0].AttemptCount -ge 1 -and $row[0].ErrorMessage) 'Failure must retain diagnostic details and an attempt count.'
    $raceAttempts = $row[0].AttemptCount
    $raceActivities = @(
        foreach ($activity in $race.activities | Where-Object { $_.activityName -eq 'RunFile' }) {
            $id = if ($activity.output.ContainsKey('pipelineRunId')) { $activity.output.pipelineRunId } else { $null }
            if ($id) { Get-AdfActivityRuns -Deployment $deployment -RunId $id }
        }
    )
    $inProgress = @($raceActivities | Where-Object { $_.activityName -eq 'SkipDuplicate' -and $_.output.value -eq 'AlreadyInProgress' })
    Assert-True ($inProgress.Count -gt 0) 'Overlapping runs must observe the atomic InProgress claim instead of all copying.'
    $recovery = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_SeedSamples' -Parameters @{
        pBlobServiceUrl = $deployment.blobServiceUrl
        pSamples = @(@{ blobName = "$folder/race/$raceFile"; content = "arrived after a failed attempt`n" })
    }
    $evidence.Add($recovery)
    if ($ManualOnly) {
        $retry = Invoke-AdfPipeline -Deployment $deployment -PipelineName 'acc_CopyNewBlob' `
            -Parameters @{ pFolderPath = $raceFolder; pFileName = $raceFile }
        $evidence.Add($retry)
        Test-CopyResult -Run $retry
    }
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(15)
    do {
        $row = @(Read-Ledger -SourcePath "$raceFolder/$raceFile")
        if ($row[0].Status -eq 'Completed') { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'Event-driven retry of Failed claim did not complete.' }
        Start-Sleep -Seconds 15
    } while ($true)
    Assert-True ($row[0].AttemptCount -eq $raceAttempts + 1 -and -not $row[0].ErrorMessage) 'A new event must reclaim Failed, copy, and record exactly one successful retry.'
    Write-Host "PASS: atomic claims block overlapping copies; copy errors remain visible, and a later $dispatch run retries the failed file successfully."
}
finally {
    foreach ($name in $temporaryPipelines) {
        $null = Invoke-Az -Arguments @('rest', '--method', 'delete', '--url', "$factoryUrl/pipelines/${name}?api-version=2018-06-01",
            '--subscription', $deployment.subscriptionId)
    }
    foreach ($file in $temporaryFiles) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
    $reportName = if ($ManualOnly) { 'event-copy-manual-test-results.json' } else { 'event-copy-test-results.json' }
    $report = Join-Path $script:ProjectRoot ".local\$reportName"
    @{ testedAtUtc = [DateTimeOffset]::UtcNow.ToString('o'); manualOnly = [bool]$ManualOnly; testFolder = $folder; results = $evidence.ToArray() } |
        ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $report -Encoding utf8NoBOM
    Write-Host "Event copy evidence: $report"
}
if ($ManualOnly) { Write-Host 'Manual copy/tracking tests passed. Automatic event delivery was NOT tested.' }
else { Write-Host 'All event-driven file copy tests passed.' }
