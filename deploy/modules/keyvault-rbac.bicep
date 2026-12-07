// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 J. Ammann & A. Tuor

@description('Name of the target Azure Key Vault (new or existing).')
param keyVaultName string

@description('Principal ID of the Automation Account Managed Identity.')
param principalId string

// Built-in RBAC role: Key Vault Secrets Officer
var keyVaultSecretsOfficerRoleId = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

resource kvSecretsOfficerAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, principalId, keyVaultSecretsOfficerRoleId)
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultSecretsOfficerRoleId)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

output roleAssignmentId string = kvSecretsOfficerAssignment.id
output keyVaultUri string = keyVault.properties.vaultUri
