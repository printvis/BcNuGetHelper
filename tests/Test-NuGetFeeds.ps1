#Requires -Version 7
<#
.SYNOPSIS
End-to-end tests for the deployed NuGet feed service.
Downloads apps from the latest release of a GitHub repository, uploads them,
and verifies the NuGet v3 endpoints on all three feeds.
Uploaded packages are intentionally left in the storage account.
#>
param(
    [Parameter(Mandatory)] [string] $BaseUrl,
    [Parameter(Mandatory)] [string] $AccessToken,
    [string] $AppsRepo = "Freddy-DK/MultiProjectRepo",
    [string] $GitHubToken
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:assertions = 0

function Assert {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:assertions++
    Write-Host "  OK: $Message"
}

$adminHeaders = @{ Authorization = "Bearer $AccessToken" }

# Reads the localization from the project's AL-Go settings (its "country" value), rather than
# inferring it from the project/artifact name.
function Get-ProjectCountry([string] $project) {
    foreach ($path in @("$project/.AL-Go/settings.json", ".github/AL-Go-Settings.json")) {
        try {
            $resp = Invoke-RestMethod "https://api.github.com/repos/$AppsRepo/contents/$path" -Headers $githubHeaders
            $settings = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($resp.content -replace '\s', ''))) | ConvertFrom-Json
            if ($settings.country) { return "$($settings.country)" }
        }
        catch {}
    }
    return ""
}

# --- Get .app files from the latest release ---
Write-Host "Downloading apps from the latest release of $AppsRepo"
$githubHeaders = @{ "X-GitHub-Api-Version" = "2022-11-28" }
if ($GitHubToken) { $githubHeaders.Authorization = "Bearer $GitHubToken"; Write-Host "  using GitHub token (length $($GitHubToken.Length))" }
else { Write-Host "  WARNING: no GitHub token supplied; calling the API anonymously" }
$releasesResponse = Invoke-WebRequest "https://api.github.com/repos/$AppsRepo/releases" -Headers $githubHeaders -SkipHttpErrorCheck
Write-Host "  GET /releases -> HTTP $($releasesResponse.StatusCode); rate-limit-remaining=$($releasesResponse.Headers['X-RateLimit-Remaining'])"
Assert ($releasesResponse.StatusCode -eq 200) "GitHub releases API returned 200 (got $($releasesResponse.StatusCode)): $($releasesResponse.Content)"
$allReleases = @($releasesResponse.Content | ConvertFrom-Json)
Write-Host "  releases returned (incl. drafts/prereleases): $($allReleases.Count)"
$allReleases | ForEach-Object { Write-Host "    - $($_.tag_name) draft=$($_.draft) prerelease=$($_.prerelease) assets=$($_.assets.Count)" }
$releases = @($allReleases | Where-Object { -not $_.draft } | Select-Object -First 1)
Assert ($releases.Count -ge 1) "found releases in $AppsRepo (got $($releases.Count))"

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) "bcnuget-tests-$([guid]::NewGuid())"
New-Item $workDir -ItemType Directory | Out-Null
# Each entry pairs the .app files from one …-Apps-<version>.zip artifact with the matching
# …-Dependencies-<version>.zip artifact (when present), so both are uploaded together.
$artifacts = @()
foreach ($release in $releases) {
    Write-Host "Release: $($release.tag_name)"
    $releaseDir = Join-Path $workDir ($release.tag_name -replace '[^\w\.-]', '_')
    New-Item $releaseDir -ItemType Directory | Out-Null
    foreach ($asset in @($release.assets | Where-Object { $_.name -match '(?i)-Apps-\d+\.\d+\.\d+\.\d+\.zip$' })) {
        $appsFile = Join-Path $releaseDir $asset.name
        Invoke-WebRequest $asset.browser_download_url -Headers $githubHeaders -OutFile $appsFile
        Expand-Archive $appsFile -DestinationPath "$appsFile-extracted"
        $apps = @(Get-ChildItem "$appsFile-extracted" -Recurse -Filter *.app)

        # Matching dependencies artifact: same name with -Apps- replaced by -Dependencies-.
        $depsName = $asset.name -replace '(?i)-Apps-', '-Dependencies-'
        $depsAsset = $release.assets | Where-Object { $_.name -eq $depsName } | Select-Object -First 1
        $depsFile = $null
        if ($depsAsset) {
            $depsFile = Join-Path $releaseDir $depsAsset.name
            Invoke-WebRequest $depsAsset.browser_download_url -Headers $githubHeaders -OutFile $depsFile
        }

        # The project name (from the artifact) only locates the AL-Go settings; the country is read from it.
        $project = $asset.name -replace '-[^-]+-Apps-\d+(\.\d+)*\.zip$', ''
        $country = Get-ProjectCountry $project
        Write-Host "  project '$project' -> country '$country'"
        $artifacts += [pscustomobject]@{ Apps = $apps; DepsZip = $depsFile; Country = $country }
    }
}
$totalApps = @($artifacts | ForEach-Object { $_.Apps }).Count
Assert ($totalApps -gt 0) "found .app files in release assets (got $totalApps)"

# --- Upload (each app artifact together with its dependencies artifact) ---
$uploaded = @()
foreach ($artifact in $artifacts) {
    $form = @{}
    $i = 0
    foreach ($app in $artifact.Apps) { $form["app$i"] = Get-Item $app.FullName; $i++ }
    if ($artifact.DepsZip) { $form['dependencies'] = Get-Item $artifact.DepsZip }
    $names = ($artifact.Apps | ForEach-Object { $_.Name }) -join ', '
    $depsLabel = if ($artifact.DepsZip) { " + deps $(Split-Path $artifact.DepsZip -Leaf)" } else { "" }
    Write-Host "Uploading $names$depsLabel (country '$($artifact.Country)')"
    $uri = "$BaseUrl/api/upload"
    if ($artifact.Country) { $uri += "?country=$($artifact.Country)" }
    $response = Invoke-WebRequest -Method Post -Uri $uri `
        -Headers $adminHeaders -Form $form -SkipHttpErrorCheck
    Write-Host "  POST /api/upload -> HTTP $($response.StatusCode)"
    Assert ($response.StatusCode -eq 200) "upload of $names succeeded (got $($response.StatusCode): $($response.Content))"
    $uploaded += ($response.Content | ConvertFrom-Json).packages
}
$uploaded = @($uploaded | Sort-Object packageId, version -Unique)
Assert ($uploaded.Count -gt 0) "uploaded packages (got $($uploaded.Count))"
$uploaded | ForEach-Object { Write-Host "  $($_.packageId) $($_.version)" }

# --- Access key management ---
$keyName = "e2e-test"
Write-Host "Testing access key endpoints"
Invoke-WebRequest -Method Delete -Uri "$BaseUrl/api/accesskeys/$keyName" -Headers $adminHeaders -SkipHttpErrorCheck | Out-Null
$created = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/accesskeys/$keyName" `
    -Headers $adminHeaders -Body '{ "feeds": ["apps", "runtime", "symbols"] }' -ContentType "application/json"
Assert ($created.key.Length -eq 64) "created access key '$keyName'"
$fetched = Invoke-RestMethod -Uri "$BaseUrl/api/accesskeys/$keyName" -Headers $adminHeaders
Assert ($fetched.key -eq $created.key) "fetched access key matches created key"
$feedHeaders = @{ Authorization = "Bearer $($created.key)" }

# --- Feed endpoints ---
# Runtime packages are produced asynchronously by the generate-runtime workflow, so only the
# apps and symbols feeds hold package content right after upload; those are verified here.
foreach ($feed in @("apps", "symbols")) {
    Write-Host "Testing feed '$feed'"
    $feedUrl = "$BaseUrl/api/$feed"

    # Metadata is public once any feed is public; otherwise it needs an access key. Content is always gated per feed.
    $anonIndex = Invoke-WebRequest "$feedUrl/index.json" -SkipHttpErrorCheck
    Assert ($anonIndex.StatusCode -in 200, 401) "anonymous service index of '$feed' is 200 or 401 (got $($anonIndex.StatusCode))"
    $metadataPublic = $anonIndex.StatusCode -eq 200
    $anonQuery = Invoke-WebRequest "$feedUrl/query?take=1" -SkipHttpErrorCheck
    if ($metadataPublic) {
        Assert ($anonQuery.StatusCode -eq 200) "anonymous search of '$feed' is public (got $($anonQuery.StatusCode))"
    }
    else {
        Assert ($anonQuery.StatusCode -eq 401) "anonymous search of '$feed' requires auth (got $($anonQuery.StatusCode))"
    }

    $index = Invoke-RestMethod "$feedUrl/index.json" -Headers $feedHeaders
    Assert ($index.version -eq "3.0.0") "service index version is 3.0.0"
    Assert (@($index.resources | Where-Object { $_.'@type' -like "SearchQueryService*" }).Count -gt 0) "service index advertises SearchQueryService"
    Assert (@($index.resources | Where-Object { $_.'@type' -like "PackageBaseAddress*" }).Count -gt 0) "service index advertises PackageBaseAddress"

    foreach ($package in $uploaded) {
        $id = $package.packageId
        $version = $package.version

        $search = Invoke-RestMethod "$feedUrl/query?q=$id&take=100" -Headers $feedHeaders
        $hit = $search.data | Where-Object id -eq $id
        Assert ($null -ne $hit) "search finds $id"
        Assert (@($hit.versions.version) -contains $version) "search result for $id contains version $version"

        $versionIndex = Invoke-RestMethod "$feedUrl/package/$id/index.json" -Headers $feedHeaders
        Assert (@($versionIndex.versions) -contains $version) "flat container lists $id $version"

        $nupkg = Join-Path $workDir "$feed-$id.$version.nupkg"
        Invoke-WebRequest "$feedUrl/package/$id/$version/$id.$version.nupkg" -Headers $feedHeaders -OutFile $nupkg
        $zip = [System.IO.Compression.ZipFile]::OpenRead($nupkg)
        try {
            Assert (@($zip.Entries | Where-Object FullName -like "*.nuspec").Count -eq 1) "$id nupkg contains a nuspec"
            Assert (@($zip.Entries | Where-Object FullName -like "*.app").Count -eq 1) "$id nupkg contains an .app file"
        }
        finally {
            $zip.Dispose()
        }

        # Metadata (nuspec) follows the same public/auth rule as the index; the nupkg content is gated per feed.
        $anonNuspec = Invoke-WebRequest "$feedUrl/package/$id/$version/$id.nuspec" -SkipHttpErrorCheck
        if ($metadataPublic) {
            Assert ($anonNuspec.StatusCode -eq 200) "nuspec of $id is public (got $($anonNuspec.StatusCode))"
        }
        else {
            Assert ($anonNuspec.StatusCode -eq 401) "nuspec of $id requires auth (got $($anonNuspec.StatusCode))"
        }
        $anonNupkg = Invoke-WebRequest "$feedUrl/package/$id/$version/$id.$version.nupkg" -SkipHttpErrorCheck
        Assert ($anonNupkg.StatusCode -in 200, 401) "anonymous nupkg of $id is public (200) or gated (401) (got $($anonNupkg.StatusCode))"

        $appDownload = Invoke-WebRequest "$feedUrl/download/$id/$version" -Headers $feedHeaders -SkipHttpErrorCheck
        Assert ($appDownload.StatusCode -eq 200) "direct download of $id $version returns 200 (got $($appDownload.StatusCode))"
        Assert ([string]$appDownload.Headers['Content-Disposition'] -match '\.app"?$') "direct download of $id serves an .app file"
        Assert ($appDownload.RawContentLength -gt 0) "direct download of $id $version returns content"
    }

    $latestByPackage = $uploaded | Group-Object packageId
    foreach ($group in $latestByPackage) {
        $id = $group.Name
        $latest = Invoke-WebRequest "$feedUrl/download/$id/latest" -Headers $feedHeaders -SkipHttpErrorCheck
        Assert ($latest.StatusCode -eq 200) "direct download of $id latest returns 200 (got $($latest.StatusCode))"
        Assert ([string]$latest.Headers['Content-Disposition'] -match '\.app"?$') "latest download of $id serves an .app file"
        Assert ($latest.RawContentLength -gt 0) "latest download of $id returns content"
    }
}

# The runtime feed is populated asynchronously by the generate-runtime workflow; verify only that
# it is reachable and advertises the push endpoint (package content is not present on upload).
Write-Host "Testing feed 'runtime' (metadata only)"
$runtimeIndex = Invoke-RestMethod "$BaseUrl/api/runtime/index.json" -Headers $feedHeaders
Assert ($runtimeIndex.version -eq "3.0.0") "runtime service index version is 3.0.0"
Assert (@($runtimeIndex.resources | Where-Object { $_.'@type' -like "PackagePublish*" }).Count -gt 0) "runtime service index advertises PackagePublish"

# Logos are extracted on upload and follow the metadata public/auth rule (or 404 when the app has none)
foreach ($package in $uploaded) {
    $logo = Invoke-WebRequest "$BaseUrl/api/logo/$($package.packageId)" -SkipHttpErrorCheck
    if ($metadataPublic) {
        Assert ($logo.StatusCode -in 200, 404) "logo endpoint public for $($package.packageId) (got $($logo.StatusCode))"
    }
    else {
        Assert ($logo.StatusCode -eq 401) "logo endpoint requires auth for $($package.packageId) (got $($logo.StatusCode))"
    }
}

# --- Private apps ---
# Content of a private app needs an access key even when its feed is public; metadata is unaffected.
# The first two uploads use runtime=false so they don't dispatch the runtime workflow again; the last
# one restores runtime generation and makes the app public.
Write-Host "Testing private apps"
$privateArtifact = $artifacts | Select-Object -First 1

function Send-AppUpload($artifact, [string] $query, [bool] $withDependencies) {
    $form = @{}
    $i = 0
    foreach ($app in $artifact.Apps) { $form["app$i"] = Get-Item $app.FullName; $i++ }
    if ($withDependencies -and $artifact.DepsZip) { $form['dependencies'] = Get-Item $artifact.DepsZip }
    $response = Invoke-WebRequest -Method Post -Uri "$BaseUrl/api/upload?$query" -Headers $adminHeaders -Form $form -SkipHttpErrorCheck
    Assert ($response.StatusCode -eq 200) "upload with '$query' succeeded (got $($response.StatusCode): $($response.Content))"
    return @(($response.Content | ConvertFrom-Json).packages)
}

function Assert-ContentAccess([object[]] $packages, [bool] $isPrivate) {
    foreach ($package in $packages) {
        $id = $package.packageId
        $version = $package.version
        foreach ($feed in @("apps", "symbols")) {
            $feedUrl = "$BaseUrl/api/$feed"
            $anonNupkg = Invoke-WebRequest "$feedUrl/package/$id/$version/$id.$version.nupkg" -SkipHttpErrorCheck
            $anonDownload = Invoke-WebRequest "$feedUrl/download/$id/$version" -SkipHttpErrorCheck
            if ($isPrivate) {
                Assert ($anonNupkg.StatusCode -eq 401) "anonymous nupkg of private $id in '$feed' is gated (got $($anonNupkg.StatusCode))"
                Assert ($anonDownload.StatusCode -eq 401) "anonymous download of private $id in '$feed' is gated (got $($anonDownload.StatusCode))"
            }
            else {
                Assert ($anonNupkg.StatusCode -in 200, 401) "anonymous nupkg of $id in '$feed' follows the feed (got $($anonNupkg.StatusCode))"
                Assert ($anonDownload.StatusCode -in 200, 401) "anonymous download of $id in '$feed' follows the feed (got $($anonDownload.StatusCode))"
            }
            $keyedNupkg = Invoke-WebRequest "$feedUrl/package/$id/$version/$id.$version.nupkg" -Headers $feedHeaders -SkipHttpErrorCheck
            $keyedDownload = Invoke-WebRequest "$feedUrl/download/$id/$version" -Headers $feedHeaders -SkipHttpErrorCheck
            Assert ($keyedNupkg.StatusCode -eq 200) "access key downloads nupkg of $id in '$feed' (got $($keyedNupkg.StatusCode))"
            Assert ($keyedDownload.StatusCode -eq 200) "access key downloads $id in '$feed' (got $($keyedDownload.StatusCode))"
        }
        if ($isPrivate -and $metadataPublic) {
            $anonNuspec = Invoke-WebRequest "$BaseUrl/api/apps/package/$id/$version/$id.nuspec" -SkipHttpErrorCheck
            Assert ($anonNuspec.StatusCode -eq 200) "nuspec of private $id stays public (got $($anonNuspec.StatusCode))"
        }
    }
}

$invalid = Invoke-WebRequest -Method Post -Uri "$BaseUrl/api/upload?private=maybe" -Headers $adminHeaders `
    -Form @{ app0 = Get-Item $privateArtifact.Apps[0].FullName } -SkipHttpErrorCheck
Assert ($invalid.StatusCode -eq 400) "upload with an invalid private value is rejected (got $($invalid.StatusCode))"

$privatePackages = Send-AppUpload $privateArtifact "private=true&runtime=false" $false
Assert-ContentAccess $privatePackages $true
Send-AppUpload $privateArtifact "runtime=false" $false | Out-Null
Write-Host "  re-upload without 'private' keeps the setting"
Assert-ContentAccess $privatePackages $true

$restoreQuery = "private=false"
if ($privateArtifact.Country) { $restoreQuery += "&country=$($privateArtifact.Country)" }
Send-AppUpload $privateArtifact $restoreQuery $true | Out-Null
Assert-ContentAccess $privatePackages $false

# Uploaded packages are left in the storage account on purpose; only the test key is removed
Invoke-WebRequest -Method Delete -Uri "$BaseUrl/api/accesskeys/$keyName" -Headers $adminHeaders -SkipHttpErrorCheck | Out-Null

Write-Host ""
Write-Host "All tests passed ($script:assertions assertions)"
