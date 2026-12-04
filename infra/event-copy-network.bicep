targetScope = 'resourceGroup'

param perimeterName string
param profileName string
param storageLocation string

@description('Current AzureEventGrid IPv4 ranges intersected with AzureCloud.<storage region>.')
@minLength(1)
@maxLength(100)
param eventGridAddressPrefixes array

resource perimeter 'Microsoft.Network/networkSecurityPerimeters@2025-01-01' existing = {
  name: perimeterName
}
resource profile 'Microsoft.Network/networkSecurityPerimeters/profiles@2025-01-01' existing = {
  parent: perimeter
  name: profileName
}
resource rule 'Microsoft.Network/networkSecurityPerimeters/profiles/accessRules@2025-01-01' = {
  parent: profile
  name: 'eventgrid-${storageLocation}-setup'
  properties: {
    direction: 'Inbound'
    addressPrefixes: eventGridAddressPrefixes
  }
}
