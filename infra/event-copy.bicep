targetScope = 'resourceGroup'

@description('Existing private SQL server and ADF managed endpoint from the SQL demonstration.')
param sqlServerName string
param location string = resourceGroup().location

resource server 'Microsoft.Sql/servers@2025-01-01' existing = {
  name: sqlServerName
}

resource tracking 'Microsoft.Sql/servers/databases@2025-01-01' = {
  parent: server
  name: 'acc_FileProcessing'
  location: location
  tags: {
    project: 'adf-parameterized-pipeline-accelerator'
    environment: 'demo'
    feature: 'event-file-copy'
  }
  sku: {
    name: 'Basic'
    tier: 'Basic'
    capacity: 5
  }
  properties: {
    maxSizeBytes: 2147483648
    requestedBackupStorageRedundancy: 'Local'
  }
}

output trackingDatabaseName string = tracking.name
