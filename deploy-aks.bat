@echo off
setlocal EnableExtensions
cd /d "%~dp0"

rem ============================================================
rem  One-go deploy of the chatbot to Azure Kubernetes Service.
rem  Usage:  deploy-aks.bat [image-tag]      (default tag: v1)
rem  Safe to run again: existing resources are reused.
rem ============================================================

set "RG=azure_cicd"
set "LOC=eastus2"
set "AKS=chatbot-aks"
set "TAG=%~1"
if "%TAG%"=="" set "TAG=v1"
set "VMSIZE=Standard_D2s_v3"

echo.
echo [1/9] Checking Azure login ...
call az account show --query id -o tsv >nul 2>&1
if errorlevel 1 (
    echo Not logged in. Opening Azure login ...
    call az login >nul || goto :fail
)
for /f "delims=" %%i in ('call az account show --query id -o tsv') do set "SUB=%%i"
for /f "delims=" %%i in ('powershell -NoProfile -Command "'chatbotacr' + ('%SUB%'.Replace('-','').Substring(0,8))"') do set "ACR=%%i"
echo Subscription: %SUB%
echo Registry:     %ACR%

echo.
echo [2/9] Installing kubectl if missing ...
where kubectl >nul 2>&1
if errorlevel 1 (
    call az aks install-cli || goto :fail
    rem Default install location of az aks install-cli
    set "PATH=%PATH%;%USERPROFILE%\.azure-kubectl"
)

echo.
echo [3/9] Registering providers and creating resource group ...
call az provider register --namespace Microsoft.ContainerService --wait || goto :fail
call az provider register --namespace Microsoft.ContainerRegistry --wait || goto :fail
call az group create -n %RG% -l %LOC% -o none || goto :fail

echo.
echo [4/9] Creating registry and building image %TAG% in Azure ...
call az acr create -g %RG% -n %ACR% --sku Basic -o none || goto :fail
call az acr build -r %ACR% -t chatbot-app:%TAG% . || goto :fail

echo.
echo [5/9] Creating AKS cluster (about 5-10 minutes the first time) ...
call az aks show -g %RG% -n %AKS% -o none >nul 2>&1
if errorlevel 1 (
    rem Create the SSH key ourselves; az's --generate-ssh-keys failed with "Incorrect padding".
    if not exist "%USERPROFILE%\.ssh" mkdir "%USERPROFILE%\.ssh"
    if not exist "%USERPROFILE%\.ssh\id_rsa.pub" (
        ssh-keygen -t rsa -b 4096 -f "%USERPROFILE%\.ssh\id_rsa" -N "" -q || goto :fail
    )
    call az aks create -g %RG% -n %AKS% --node-count 1 --node-vm-size %VMSIZE% --ssh-key-value "%USERPROFILE%\.ssh\id_rsa.pub" --attach-acr %ACR% -o none || goto :fail
) else (
    echo Cluster already exists, making sure the registry is attached ...
    call az aks update -g %RG% -n %AKS% --attach-acr %ACR% -o none || goto :fail
)

echo.
echo [6/9] Connecting kubectl ...
call az aks get-credentials -g %RG% -n %AKS% --overwrite-existing || goto :fail
kubectl get nodes || goto :fail

echo.
echo [7/9] Creating the OpenAI secret ...
if "%OPENAI_API_KEY%"=="" set /p "OPENAI_API_KEY=Paste your OpenAI API key: "
if "%OPENAI_API_KEY%"=="" (
    echo No key given.
    goto :fail
)
kubectl create secret generic chatbot-secrets --from-literal=OPENAI_API_KEY=%OPENAI_API_KEY% --dry-run=client -o yaml | kubectl apply -f - || goto :fail

echo.
echo [8/9] Deploying to the cluster ...
set "IMG_REGISTRY=%ACR%.azurecr.io"
set "IMG_TAG=%TAG%"
powershell -NoProfile -Command "(Get-Content 'k8s\deployment.yaml') -replace 'ACR_PLACEHOLDER',$env:IMG_REGISTRY -replace 'TAG_PLACEHOLDER',$env:IMG_TAG | Set-Content -Encoding ascii 'k8s\.deployment.rendered.yaml'" || goto :fail
kubectl apply -f k8s\.deployment.rendered.yaml || goto :fail
del k8s\.deployment.rendered.yaml >nul 2>&1
kubectl apply -f k8s\service.yaml || goto :fail
kubectl rollout status deployment/chatbot-app --timeout=300s || goto :fail

echo.
echo [9/9] Waiting for the public IP ...
set "IP="
set /a TRIES=0
:waitip
for /f "delims=" %%i in ('kubectl get service chatbot-app -o jsonpath^="{.status.loadBalancer.ingress[0].ip}" 2^>nul') do set "IP=%%i"
if defined IP goto :gotip
set /a TRIES+=1
if %TRIES% GEQ 30 (
    echo Timed out waiting for the external IP. Run: kubectl get service chatbot-app
    goto :fail
)
timeout /t 10 /nobreak >nul
goto :waitip

:gotip
echo.
echo Testing http://%IP%/health ...
powershell -NoProfile -Command "for($i=0;$i -lt 10;$i++){try{(Invoke-WebRequest -UseBasicParsing http://%IP%/health).Content;exit 0}catch{Start-Sleep 6}};exit 1"
echo.
echo ============================================================
echo  Done.  API docs: http://%IP%/docs
echo  To delete the cluster (stops billing):
echo    az aks delete -g %RG% -n %AKS% --yes
echo ============================================================
echo.
pause
endlocal
exit /b 0

:fail
echo.
echo *** Failed. Fix the error above and run this file again. ***
echo.
pause
endlocal
exit /b 1
