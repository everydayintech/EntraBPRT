// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 J. Ammann & A. Tuor
// AI Disclosure: 0rwx.com AI:W (https://0rwx.com)

targetScope = 'resourceGroup'

@description('Azure region for all newly created resources.')
param location string = resourceGroup().location

@description('Name of the Azure Automation Account to create.')
@minLength(6)
@maxLength(50)
param automationAccountName string = 'aa-entrabprt-${uniqueString(resourceGroup().id)}'

@description('Set to true to reuse an existing Azure Key Vault instead of creating a new one.')
param useExistingKeyVault bool = false

@description('Name of the Azure Key Vault (new or existing, 3-24 alphanumeric/hyphen characters).')
@minLength(3)
@maxLength(24)
param keyVaultName string = 'kv-bprt-${take(uniqueString(resourceGroup().id), 10)}'

@description('Resource group of the existing Key Vault when useExistingKeyVault is true. Defaults to the current resource group.')
param existingKeyVaultResourceGroup string = resourceGroup().name

@description('Entra ID tenant GUID where the BPRT will be created.')
param tenantId string = tenant().tenantId

@description('Key Vault secret name where the refreshed BPRT will be stored.')
param bprtSecretName string = 'entra-bprt'

@description('Key Vault secret name holding the JSON credential {"username":"...","password":"..."} of the dedicated BPRT service account.')
param credentialSecretName string = 'entra-bprt-service-account'

@description('Display name assigned to Entra ID package_<guid> bulk enrollment accounts.')
param packageName string = 'EntraBPRT-Auto'

@description('Requested BPRT lifetime in days from UTC date (Entra ID hard maximum is 90).')
@minValue(1)
@maxValue(90)
param validityDays int = 90

@description('Rotate the BPRT when the existing Key Vault secret has this many days or fewer remaining.')
@minValue(0)
@maxValue(89)
param renewBeforeDays int = 14

@description('Install the EntraBPRT PowerShell 7.2 module automatically from the PowerShell Gallery.')
param installModuleFromGallery bool = true

@description('PowerShell Gallery package URI for EntraBPRT.')
param modulePackageUri string = 'https://www.powershellgallery.com/api/v2/package/EntraBPRT'

@description('Optional HTTPS URI to deploy/runbooks/Sync-EntraBPRT.ps1 to automatically import, publish, and link the weekly schedule. Leave empty to upload the runbook locally after deployment.')
param runbookContentUri string = ''

@description('UTC start time for the weekly sync schedule (must be at least 5 minutes in the future).')
param scheduleStartTime string = dateTimeAdd(utcNow('u'), 'PT1H')

@description('Resource tags applied to newly created resources.')
param tags object = {
  ManagedBy: 'EntraBPRT'
}

var targetKeyVaultResourceGroup = (useExistingKeyVault && !empty(existingKeyVaultResourceGroup)) ? existingKeyVaultResourceGroup : resourceGroup().name
var runbookName = 'Sync-EntraBPRT'
var scheduleName = 'Weekly-EntraBPRT-Sync'

resource newKeyVault 'Microsoft.KeyVault/vaults@2023-07-01' = if (!useExistingKeyVault) {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    publicNetworkAccess: 'Enabled'
  }
}

resource automationAccount 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: automationAccountName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    sku: {
      name: 'Basic'
    }
    publicNetworkAccess: true
  }
}

module keyVaultRbac './modules/keyvault-rbac.bicep' = {
  name: 'kv-rbac-${uniqueString(automationAccount.id, keyVaultName)}'
  scope: resourceGroup(targetKeyVaultResourceGroup)
  dependsOn: [
    newKeyVault
  ]
  params: {
    keyVaultName: keyVaultName
    principalId: automationAccount.identity.principalId
  }
}

resource entraBprtModule 'Microsoft.Automation/automationAccounts/powershell72Modules@2023-11-01' = if (installModuleFromGallery) {
  parent: automationAccount
  name: 'EntraBPRT'
  properties: {
    contentLink: {
      uri: modulePackageUri
    }
  }
}

resource syncRunbook 'Microsoft.Automation/automationAccounts/runbooks@2023-11-01' = {
  parent: automationAccount
  name: runbookName
  location: location
  tags: tags
  properties: {
    runbookType: 'PowerShell72'
    logProgress: true
    logVerbose: false
    description: 'Refreshes the Entra ID Bulk Enrollment Token (BPRT) and stores it in Azure Key Vault using Managed Identity.'
    publishContentLink: empty(runbookContentUri)
      ? null
      : {
          uri: runbookContentUri
        }
  }
}

resource weeklySchedule 'Microsoft.Automation/automationAccounts/schedules@2023-11-01' = {
  parent: automationAccount
  name: scheduleName
  properties: {
    description: 'Runs Sync-EntraBPRT weekly; rotation occurs automatically when <= renewBeforeDays remain.'
    startTime: scheduleStartTime
    frequency: 'Week'
    interval: 1
    timeZone: 'UTC'
  }
}

resource weeklyJobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2023-11-01' = if (!empty(runbookContentUri)) {
  parent: automationAccount
  name: guid(automationAccount.id, runbookName, scheduleName)
  dependsOn: [
    syncRunbook
    weeklySchedule
  ]
  properties: {
    runbook: {
      name: runbookName
    }
    schedule: {
      name: scheduleName
    }
    parameters: {
      TenantId: tenantId
      VaultName: keyVaultName
      SecretName: bprtSecretName
      CredentialSecretName: credentialSecretName
      PackageName: packageName
      ValidityDays: string(validityDays)
      RenewBeforeDays: string(renewBeforeDays)
    }
  }
}

output automationAccountName string = automationAccount.name
output automationPrincipalId string = automationAccount.identity.principalId
output keyVaultName string = keyVaultName
output keyVaultResourceGroup string = targetKeyVaultResourceGroup
output keyVaultUri string = keyVaultRbac.outputs.keyVaultUri
output runbookName string = syncRunbook.name
output scheduleName string = weeklySchedule.name
output bprtSecretName string = bprtSecretName
output credentialSecretName string = credentialSecretName
