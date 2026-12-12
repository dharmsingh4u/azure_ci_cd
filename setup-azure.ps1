# One-time Azure setup for the GitHub Actions pipeline. Run "az login" first.
# Usage: .\setup-azure.ps1 -Repo "your-github-user/your-repo"
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [string]$Location = "eastus2",
    [string]$ResourceGroup = "azure_cicd",
    # Only needed if the pipeline login fails: paste the subject shown in the error.
    [string]$Subject
)

$ErrorActionPreference = "Stop"

function Invoke-AzCli {
    $output = & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: az $args" }
    $output
}

$account = Invoke-AzCli account show -o json | ConvertFrom-Json
Write-Host "Using subscription: $($account.name)"

foreach ($provider in "Microsoft.App", "Microsoft.OperationalInsights", "Microsoft.ContainerRegistry", "Microsoft.ManagedIdentity", "Microsoft.ContainerService") {
    Write-Host "Registering $provider ..."
    Invoke-AzCli provider register --namespace $provider --wait
}

$group = Invoke-AzCli group create -n $ResourceGroup -l $Location -o json | ConvertFrom-Json

# Identity 1: GitHub Actions signs in as this to deploy.
$deploy = Invoke-AzCli identity create -g $ResourceGroup -n chatbot-github-identity -o json | ConvertFrom-Json
# Identity 2: the container app uses this to pull images from the registry.
$pull = Invoke-AzCli identity create -g $ResourceGroup -n chatbot-pull-identity -o json | ConvertFrom-Json

Invoke-AzCli role assignment create --assignee-object-id $deploy.principalId --assignee-principal-type ServicePrincipal --role Contributor --scope $group.id -o none
# Lets the pipeline create an AKS cluster with the registry attached (that needs a role assignment).
Invoke-AzCli role assignment create --assignee-object-id $deploy.principalId --assignee-principal-type ServicePrincipal --role "Role Based Access Control Administrator" --scope $group.id -o none
Invoke-AzCli role assignment create --assignee-object-id $pull.principalId --assignee-principal-type ServicePrincipal --role AcrPull --scope $group.id -o none

# GitHub uses one of two subject formats, depending on how old the repository is.
$subjects = @{ "github-main" = "repo:${Repo}:ref:refs/heads/main" }
if ($Subject) {
    $subjects["github-main-custom"] = $Subject
}
else {
    try {
        $info = Invoke-RestMethod "https://api.github.com/repos/$Repo"
        $owner, $name = $Repo -split "/"
        $subjects["github-main-immutable"] = "repo:$owner@$($info.owner.id)/$name@$($info.id):ref:refs/heads/main"
    }
    catch {
        Write-Warning "Could not read $Repo (private or not created yet). If the pipeline login fails with AADSTS700213, run this again with -Subject '<subject from the error>'."
    }
}

foreach ($entry in $subjects.GetEnumerator()) {
    Invoke-AzCli identity federated-credential create -g $ResourceGroup --identity-name chatbot-github-identity -n $entry.Key `
        --issuer https://token.actions.githubusercontent.com --subject $entry.Value --audiences api://AzureADTokenExchange -o none
}

# Registry names must be globally unique and contain only letters and numbers.
$acrName = "chatbotacr" + $account.id.Replace("-", "").Substring(0, 8)

Write-Host ""
Write-Host "In GitHub: Settings > Secrets and variables > Actions"
Write-Host "Secrets tab:"
Write-Host "  AZURE_CLIENT_ID       = $($deploy.clientId)"
Write-Host "  AZURE_TENANT_ID       = $($account.tenantId)"
Write-Host "  AZURE_SUBSCRIPTION_ID = $($account.id)"
Write-Host "Variables tab:"
Write-Host "  ACR_NAME              = $acrName"
