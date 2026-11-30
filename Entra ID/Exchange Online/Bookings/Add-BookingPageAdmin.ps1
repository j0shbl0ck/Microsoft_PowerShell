<#
.SYNOPSIS
    Finds an existing shared Microsoft Bookings page by its mailbox username and assigns a user as an administrator by UPN.

.NOTES
    Author: Josh Block
    Date: 11.30.2026
    Type: Public
    Version: 1.2.0

.LINK
    https://github.com/j0shbl0ck
    https://learn.microsoft.com/en-us/graph/api/bookingbusiness-get
    https://learn.microsoft.com/en-us/graph/api/bookingbusiness-post-staffmembers
    https://learn.microsoft.com/en-us/graph/api/bookingstaffmember-update
#>

# Connects APP-ONLY through an existing enterprise app using a client secret.
# App-only CANNOT create booking pages (Microsoft supports delegated only for that call), so the page must
# already exist - create it with New-SharedBookingPage.ps1 or in the Bookings web UI first.
# The enterprise app needs these APPLICATION permissions with admin consent:
#   - BookingsAppointment.ReadWrite.All  - required to READ the booking page app-only (GET returns 401 without it,
#                                          even when Bookings.ReadWrite.All is granted)
#   - Bookings.ReadWrite.All             - add/promote staff (Bookings.Manage.All also works)
#   - User.Read.All                      - resolve the admin and the page mailbox by UPN/username
# Graph only accepts the Application (client) ID for a client-secret sign-in. To enter an app NAME instead,
# add it to $KnownApps below (name = app ID).
# Requires Microsoft.Graph.Authentication, Microsoft.Graph.Bookings, Microsoft.Graph.Users.

Clear-Host

#region Config
$StaffTimeZone = "Central Standard Time"
$KnownApps     = @{
    # "Bookings Automation" = "00000000-0000-0000-0000-000000000000"
}
#endregion

#region Functions
function Write-Step   { param([string]$m) Write-Host "`n>> $m" -ForegroundColor Cyan }
function Write-Ok     { param([string]$m) Write-Host "   [OK]   $m" -ForegroundColor Green }
function Write-Warn   { param([string]$m) Write-Host "   [WARN] $m" -ForegroundColor Yellow }
function Write-Fail   { param([string]$m) Write-Host "   [FAIL] $m" -ForegroundColor Red }

function Resolve-BookingMailbox {
    # Turns a bare username (no @) into the booking mailbox's full address by checking the directory.
    # Booking pages are backed by a mailbox account in Entra ID, so they show up as user objects.
    param([string]$Username)
    $safe = $Username.Replace("'", "''")
    @(Get-MgUser -Filter "startswith(mail,'$safe@') or startswith(userPrincipalName,'$safe@')" `
        -Property Id, DisplayName, Mail, UserPrincipalName -ConsistencyLevel eventual -CountVariable c -All -ErrorAction Stop |
        Where-Object { $_.Mail })
}
#endregion

#region Module check
Write-Step "Checking Microsoft Graph modules"
foreach ($mod in @("Microsoft.Graph.Authentication", "Microsoft.Graph.Bookings", "Microsoft.Graph.Users")) {
    if (-not (Get-Module -ListAvailable -Name $mod)) {
        Write-Fail "$mod is not installed. Run your module installer first."
        return
    }
    Write-Ok "$mod found"
}
Import-Module Microsoft.Graph.Authentication, Microsoft.Graph.Bookings, Microsoft.Graph.Users -ErrorAction Stop
#endregion

#region Connect
Write-Host "`n=== Connect through the enterprise app (client secret) ===" -ForegroundColor White

$GuidPattern = '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
do {
    $TenantId = (Read-Host "Tenant ID").Trim()
    if ($TenantId -notmatch $GuidPattern) { Write-Warn "Tenant ID must be a GUID (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)." }
} until ($TenantId -match $GuidPattern)

$AppId = $null
do {
    $appInput = (Read-Host "App name or Application (client) ID").Trim()
    if ($appInput -match $GuidPattern) {
        $AppId = $appInput
    }
    else {
        $key = $KnownApps.Keys | Where-Object { $_ -eq $appInput } | Select-Object -First 1
        if ($key) {
            $AppId = $KnownApps[$key]
            Write-Ok "'$key' -> $AppId"
        }
        elseif ([string]::IsNullOrWhiteSpace($appInput)) {
            Write-Warn "Value cannot be blank."
        }
        else {
            Write-Warn "'$appInput' isn't a GUID or a name in `$KnownApps. Enter the Application ID, or add the name to `$KnownApps."
        }
    }
} until ($AppId)

do {
    $Secret = Read-Host "Client secret" -AsSecureString
    if ($Secret.Length -eq 0) { Write-Warn "Client secret cannot be blank." }
} until ($Secret.Length -gt 0)

Write-Step "Signing in to Microsoft Graph (app-only, app $AppId)"
try {
    $cred = [System.Management.Automation.PSCredential]::new($AppId, $Secret)
    Connect-MgGraph -TenantId $TenantId -ClientSecretCredential $cred -NoWelcome -ErrorAction Stop
    $ctx = Get-MgContext
    if ($ctx.AuthType -ne "AppOnly") {
        Write-Fail "Expected an app-only connection but got '$($ctx.AuthType)'. Aborting."
        Disconnect-MgGraph | Out-Null
        return
    }
    Write-Ok "Connected as app '$($ctx.AppName)'"

    # Show what the token actually carries, then warn early about anything missing
    $roles = @($ctx.Scopes)
    Write-Host "   Token roles: $(if ($roles) { $roles -join ', ' } else { '(none - no application permissions consented)' })" -ForegroundColor Gray

    $hasRead     = $roles -contains "BookingsAppointment.ReadWrite.All"
    $hasBookings = $roles | Where-Object { $_ -in "Bookings.ReadWrite.All", "Bookings.Manage.All" }
    $hasUsers    = $roles | Where-Object { $_ -in "User.Read.All", "User.ReadWrite.All", "Directory.Read.All", "Directory.ReadWrite.All" }
    if (-not $hasRead)     { Write-Warn "Missing BookingsAppointment.ReadWrite.All (application). Reading the booking page will return 401 Unauthorized." }
    if (-not $hasBookings) { Write-Warn "Missing Bookings.ReadWrite.All / Bookings.Manage.All (application). Adding staff will fail." }
    if (-not $hasUsers)    { Write-Warn "Missing User.Read.All (application). UPN lookup will fail." }
}
catch {
    Write-Fail "Graph connection failed: $($_.Exception.Message)"
    return
}
finally {
    Remove-Variable cred -ErrorAction SilentlyContinue
}
#endregion

#region Find booking page
Write-Host "`n=== Assign Booking Page Admin ===" -ForegroundColor White

$Business = $null
$AllPages = $null
while (-not $Business) {
    $PageUser = (Read-Host "Booking page username (e.g. AgentReviews or AgentReviews@contoso.com)").Trim()
    if ([string]::IsNullOrWhiteSpace($PageUser)) { Write-Warn "Username cannot be blank."; continue }

    # Full address entered -> use it as-is. Bare username -> find the matching mailbox address in the directory.
    if ($PageUser -like "*@*") {
        $PageAddress = $PageUser
    }
    else {
        Write-Step "Resolving '$PageUser' to a mailbox address"
        try { $found = Resolve-BookingMailbox -Username $PageUser }
        catch {
            Write-Warn "Directory lookup failed: $($_.Exception.Message). Enter the full address instead."
            continue
        }
        if ($found.Count -eq 0) {
            Write-Warn "No mailbox with username '$PageUser' was found. Try again or enter the full address."
            continue
        }
        if ($found.Count -gt 1) {
            Write-Warn "$($found.Count) mailboxes match that username:"
            for ($i = 0; $i -lt $found.Count; $i++) { Write-Host ("   [{0}] {1}  <{2}>" -f ($i + 1), $found[$i].DisplayName, $found[$i].Mail) }
            $pick = Read-Host "Pick a number"
            if ($pick -notmatch '^\d+$' -or [int]$pick -lt 1 -or [int]$pick -gt $found.Count) { Write-Warn "Invalid choice."; continue }
            $PageAddress = $found[[int]$pick - 1].Mail
        }
        else {
            $PageAddress = $found[0].Mail
        }
    }

    # The booking page ID is its mailbox address. GET-by-ID can return 401 app-only, but the list call works,
    # so list all pages (id + displayName only, max 500) and match the address locally. No query string = no quote issues.
    Write-Step "Looking up booking page '$PageAddress'"
    if (-not $AllPages) {
        try {
            $AllPages = @((Invoke-MgGraphRequest -Method GET -Uri "v1.0/solutions/bookingBusinesses" -ErrorAction Stop).value)
        }
        catch {
            Write-Fail "Could not list booking pages: $($_.Exception.Message)"
            Write-Host "          Check the app's APPLICATION permissions (Bookings.Read.All / BookingsAppointment.ReadWrite.All) and admin consent." -ForegroundColor Yellow
            Disconnect-MgGraph | Out-Null
            return
        }
    }
    $Business = $AllPages | Where-Object { $_.id -eq $PageAddress } | Select-Object -First 1
    if (-not $Business) { Write-Warn "No booking page with address '$PageAddress' was found. Try again." }
}
$BusinessId = $Business.id
Write-Ok "Found '$($Business.displayName)' ($BusinessId)"
#endregion

#region Resolve admin
Write-Step "Looking up administrator"
$Admin = $null
while (-not $Admin) {
    $upn = (Read-Host "Admin UPN").Trim()
    if ([string]::IsNullOrWhiteSpace($upn)) { Write-Warn "UPN cannot be blank."; continue }
    try {
        $u = Get-MgUser -UserId $upn -Property Id, DisplayName, Mail, UserPrincipalName, AccountEnabled -ErrorAction Stop
        if (-not $u.AccountEnabled) { Write-Warn "$upn is disabled. Enter a different user."; continue }
        if (-not $u.Mail)           { Write-Warn "$upn has no mailbox/mail address. Enter a different user."; continue }
        Write-Ok "$($u.DisplayName) <$($u.Mail)>"
        $Admin = $u
    }
    catch {
        Write-Warn "User '$upn' not found. Try again."
    }
}
#endregion

#region Confirm
Write-Host "`n--------------- REVIEW ---------------" -ForegroundColor White
Write-Host "Booking page : $($Business.displayName)"
Write-Host "Booking ID   : $BusinessId"
Write-Host "Admin        : $($Admin.DisplayName) <$($Admin.Mail)>"
Write-Host "--------------------------------------" -ForegroundColor White
if ((Read-Host "Assign this administrator? (Y/N) [N]") -notmatch '^[Yy]') {
    Write-Host "Cancelled. No changes made." -ForegroundColor Yellow
    Disconnect-MgGraph | Out-Null
    return
}
#endregion

#region Assign admin
Write-Step "Assigning administrator"
try {
    $Staff = @(Get-MgBookingBusinessStaffMember -BookingBusinessId $BusinessId -All -ErrorAction Stop)
}
catch {
    Write-Fail "Could not read staff list: $($_.Exception.Message)"
    Disconnect-MgGraph | Out-Null
    return
}

$match = $Staff | Where-Object { $_.AdditionalProperties.emailAddress -eq $Admin.Mail } | Select-Object -First 1
try {
    if ($match) {
        if ($match.AdditionalProperties.role -eq "administrator") {
            Write-Ok "$($Admin.DisplayName) is already an administrator. Nothing to change."
        }
        else {
            Update-MgBookingBusinessStaffMember -BookingBusinessId $BusinessId -BookingStaffMemberBaseId $match.Id -BodyParameter @{
                "@odata.type" = "#microsoft.graph.bookingStaffMember"
                role          = "administrator"
            } -ErrorAction Stop
            Write-Ok "$($Admin.DisplayName) promoted from '$($match.AdditionalProperties.role)' to administrator"
        }
    }
    else {
        New-MgBookingBusinessStaffMember -BookingBusinessId $BusinessId -BodyParameter @{
            "@odata.type"              = "#microsoft.graph.bookingStaffMember"
            displayName                = $Admin.DisplayName
            emailAddress               = $Admin.Mail
            role                       = "administrator"
            timeZone                   = $StaffTimeZone
            useBusinessHours           = $true
            isEmailNotificationEnabled = $true
        } -ErrorAction Stop | Out-Null
        Write-Ok "$($Admin.DisplayName) added as administrator"
    }
}
catch {
    Write-Fail "Could not assign $($Admin.DisplayName): $($_.Exception.Message)"
}
#endregion

#region Summary
Write-Step "Current staff list"
try {
    Get-MgBookingBusinessStaffMember -BookingBusinessId $BusinessId -All -ErrorAction Stop | ForEach-Object {
        [PSCustomObject]@{
            DisplayName = $_.AdditionalProperties.displayName
            Email       = $_.AdditionalProperties.emailAddress
            Role        = $_.AdditionalProperties.role
        }
    } | Format-Table -AutoSize
}
catch { Write-Warn "Could not read final staff list: $($_.Exception.Message)" }

Write-Host "================ SUMMARY ================" -ForegroundColor White
Write-Host "Booking page : $($Business.displayName)"
Write-Host "Booking ID   : $BusinessId"
Write-Host "Admin        : $($Admin.Mail)"
Write-Host "=========================================" -ForegroundColor White

Disconnect-MgGraph | Out-Null
Write-Host "`nDone." -ForegroundColor Green
#endregion
