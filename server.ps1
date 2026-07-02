# server.ps1 - Native PowerShell Backend Server for SignalCRM
# Runs on Port 8000

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrEmpty($scriptDir)) {
    $scriptDir = Get-Location
}

$publicDir = Join-Path $scriptDir "public"
$leadsFile = Join-Path $scriptDir "leads.json"
$settingsFile = Join-Path $scriptDir "settings.json"

# Ensure leads and settings files exist
if (-not (Test-Path $leadsFile)) {
    "[]" | Out-File $leadsFile -Encoding utf8
}
if (-not (Test-Path $settingsFile)) {
    # Default settings
    $defaultSettings = @{
        icp = @{
            jobTitles = @("CTO", "VP of Engineering", "Head of IT", "Engineering Manager")
            industries = @("Software", "Technology", "SaaS", "IT Services")
            companySizes = @("10-50", "50-200", "200-500")
            locations = @("US", "UK", "Canada", "London", "New York")
            keywords = @("hiring", "looking for", "engineering team", "software engineer")
            signalPhrases = @("raised funding", "Series A", "RFP", "migrating to", "scaling up")
            competitors = @()
        }
        googleOauth = @{
            clientId = ""
            clientSecret = ""
            accessToken = ""
            refreshToken = ""
            expiry = ""
        }
        smtp = @{
            host = "smtp.gmail.com"
            port = 587
            username = ""
            password = ""
            useSsl = $true
            fromEmail = ""
            toEmail = ""
        }
        syncState = @{
            lastSyncTime = "Never"
            lastDigestDate = "Never"
        }
    }
    $defaultSettings | ConvertTo-Json -Depth 5 | Out-File $settingsFile -Encoding utf8
}

function Log-Msg ($msg) {
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Write-Host "[$timestamp] $msg" -ForegroundColor Cyan
}

function Get-Settings {
    try {
        $content = Get-Content $settingsFile -Raw -ErrorAction Stop
        return $content | ConvertFrom-Json
    } catch {
        Log-Msg "Error reading settings: $_"
        return $null
    }
}

function Save-Settings ($settings) {
    try {
        $settings | ConvertTo-Json -Depth 5 | Out-File $settingsFile -Encoding utf8 -ErrorAction Stop
    } catch {
        Log-Msg "Error saving settings: $_"
    }
}

function Get-Leads {
    try {
        $content = Get-Content $leadsFile -Raw -ErrorAction Stop
        return $content | ConvertFrom-Json
    } catch {
        Log-Msg "Error reading leads: $_"
        return @()
    }
}

function Save-Leads ($leads) {
    try {
        $leads | ConvertTo-Json -Depth 5 | Out-File $leadsFile -Encoding utf8 -ErrorAction Stop
    } catch {
        Log-Msg "Error saving leads: $_"
    }
}

# Decodes a Base64Url string (Gmail API format) to standard UTF8 string
function Decode-Base64Url ($base64Url) {
    try {
        $base64 = $base64Url.Replace('-', '+').Replace('_', '/')
        switch ($base64.Length % 4) {
            2 { $base64 += "=="; break }
            3 { $base64 += "="; break }
        }
        $bytes = [Convert]::FromBase64String($base64)
        return [System.Text.Encoding]::UTF8.GetString($bytes)
    } catch {
        Log-Msg "Base64Url decode failed: $_"
        return ""
    }
}

# Recursively finds the HTML body part in a multipart Gmail message
function Get-HtmlBody ($part) {
    if ($part.mimeType -eq "text/html" -and $part.body.data) {
        return $part.body.data
    }
    if ($part.parts) {
        foreach ($subPart in $part.parts) {
            $data = Get-HtmlBody $subPart
            if ($data) { return $data }
        }
    }
    return $null
}

# Lead Scoring Logic
function Score-Lead ($lead, $icp) {
    $kwScore = 1
    $matchedKeywords = @()
    $matchedSignals = @()
    
    $textToSearch = ($lead.title + " " + $lead.snippet).ToLower()
    
    foreach ($kw in $icp.keywords) {
        if ($textToSearch.Contains($kw.ToLower())) {
            $matchedKeywords += $kw
            $kwScore += 3
        }
    }
    foreach ($sig in $icp.signalPhrases) {
        if ($textToSearch.Contains($sig.ToLower())) {
            $matchedSignals += $sig
            $kwScore += 4
        }
    }
    if ($kwScore -gt 10) { $kwScore = 10 }
    
    $locScore = 1
    $matchedLocations = @()
    foreach ($loc in $icp.locations) {
        if ($textToSearch.Contains($loc.ToLower())) {
            $matchedLocations += $loc
            $locScore = 10
            break
        }
    }
    if ($locScore -eq 1) { $locScore = 3 } # Default fallback for scored leads
    
    $icpScore = 2
    $matchedTitles = @()
    $matchedIndustries = @()
    $matchedSizes = @()
    
    foreach ($title in $icp.jobTitles) {
        if ($textToSearch.Contains($title.ToLower())) {
            $matchedTitles += $title
            $icpScore += 3
        }
    }
    foreach ($ind in $icp.industries) {
        if ($textToSearch.Contains($ind.ToLower())) {
            $matchedIndustries += $ind
            $icpScore += 3
        }
    }
    foreach ($size in $icp.companySizes) {
        if ($textToSearch.Contains($size.ToLower())) {
            $matchedSizes += $size
            $icpScore += 2
        }
    }
    if ($icpScore -gt 10) { $icpScore = 10 }
    
    # Calculate Overall Score (40% keyword, 40% ICP, 20% location)
    $overall = [Math]::Round(($kwScore * 0.4) + ($icpScore * 0.4) + ($locScore * 0.2))
    if ($overall -lt 1) { $overall = 1 }
    if ($overall -gt 10) { $overall = 10 }
    
    $reasons = @()
    if ($matchedKeywords.Count -gt 0) { $reasons += "keywords matched (" + ($matchedKeywords -join ", ") + ")" }
    if ($matchedSignals.Count -gt 0) { $reasons += "signals matched (" + ($matchedSignals -join ", ") + ")" }
    if ($matchedTitles.Count -gt 0) { $reasons += "job roles matched (" + ($matchedTitles -join ", ") + ")" }
    if ($matchedLocations.Count -gt 0) { $reasons += "location matched (" + ($matchedLocations -join ", ") + ")" }
    
    if ($reasons.Count -gt 0) {
        $reasonStr = "Matched: " + ($reasons -join "; ") + "."
    } else {
        $reasonStr = "Alert matched, but no specific ICP indicators in snippet."
    }
    
    $result = [PSCustomObject]@{
        id = $lead.id
        company = $lead.company
        title = $lead.title
        url = $lead.url
        snippet = $lead.snippet
        source = $lead.source
        dateFound = $lead.dateFound
        status = $lead.status
        notes = $lead.notes
        keywordScore = $kwScore
        locationScore = $locScore
        icpScore = $icpScore
        overallScore = $overall
        matchReason = $reasonStr
    }
    return $result
}

# Refreshes Gmail Access Token using stored Refresh Token
function Refresh-OAuthToken ($settings) {
    if (-not $settings.googleOauth.refreshToken) {
        return $null
    }
    
    Log-Msg "Refreshing Google Access Token..."
    
    try {
        $body = @{
            client_id = $settings.googleOauth.clientId
            client_secret = $settings.googleOauth.clientSecret
            refresh_token = $settings.googleOauth.refreshToken
            grant_type = "refresh_token"
        }
        
        $response = Invoke-RestMethod -Uri "https://oauth2.googleapis.com/token" -Method Post -Body $body -ErrorAction Stop
        
        $settings.googleOauth.accessToken = $response.access_token
        $expiryDate = [DateTime]::UtcNow.AddSeconds($response.expires_in)
        $settings.googleOauth.expiry = $expiryDate.ToString("o")
        
        Save-Settings $settings
        Log-Msg "Token refreshed successfully. Expires at: $($settings.googleOauth.expiry)"
        return $response.access_token
    } catch {
        Log-Msg "Token refresh failed: $_"
        return $null
    }
}

# Assures we have a valid access token, refreshing if necessary
function Get-ValidAccessToken ($settings) {
    if (-not $settings.googleOauth.refreshToken) {
        return $null
    }
    
    if (-not $settings.googleOauth.expiry) {
        return Refresh-OAuthToken $settings
    }
    
    $expiry = [DateTime]::Parse($settings.googleOauth.expiry)
    $now = [DateTime]::UtcNow
    
    # If expiring in less than 5 minutes, refresh
    if ($now -ge $expiry.AddMinutes(-5)) {
        return Refresh-OAuthToken $settings
    }
    
    return $settings.googleOauth.accessToken
}

# Sync Gmail messages from Google Alerts
function Sync-Alerts {
    $settings = Get-Settings
    $accessToken = Get-ValidAccessToken $settings
    if (-not $accessToken) {
        Log-Msg "Cannot sync alerts: Gmail OAuth not connected or settings incomplete."
        return 0
    }
    
    Log-Msg "Syncing Google Alerts from Gmail inbox..."
    
    try {
        # Search inbox for alerts from sender googlealerts-noreply@google.com
        $queryUrl = "https://gmail.googleapis.com/gmail/v1/users/me/messages?q=from:googlealerts-noreply@google.com"
        $listResponse = Invoke-RestMethod -Uri $queryUrl -Headers @{ Authorization = "Bearer $accessToken" } -Method Get -ErrorAction Stop
        
        if (-not $listResponse.messages) {
            Log-Msg "No Google Alerts found."
            $settings.syncState.lastSyncTime = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            Save-Settings $settings
            return 0
        }
        
        $leads = Get-Leads
        $newCount = 0
        
        # We only retrieve the last 15 alert emails to avoid throttling and hit limits
        $messages = $listResponse.messages
        if ($messages.Count -gt 15) {
            $messages = $messages[0..14]
        }
        
        foreach ($msg in $messages) {
            $msgId = $msg.id
            
            # Fetch full message
            $msgUrl = "https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId"
            $messageData = Invoke-RestMethod -Uri $msgUrl -Headers @{ Authorization = "Bearer $accessToken" } -Method Get -ErrorAction Stop
            
            # Find publish date (internalDate is millisecond timestamp)
            $epoch = [DateTime] "1970-01-01"
            $dateFound = $epoch.AddMilliseconds([double]$messageData.internalDate).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
            
            # Find subject to get query keywords
            $headers = $messageData.payload.headers
            $subject = ""
            foreach ($h in $headers) {
                if ($h.name -eq "Subject") {
                    $subject = $h.value
                    break
                }
            }
            
            # Extract HTML body
            $bodyData = $messageData.payload.body.data
            if (-not $bodyData) {
                $bodyData = Get-HtmlBody $messageData.payload
            }
            
            if (-not $bodyData) {
                continue
            }
            
            $html = Decode-Base64Url $bodyData
            if (-not $html) {
                continue
            }
            
            # Regular Expression to parse result links inside HTML
            # Google Alerts format contains standard redirection hrefs
            $regexPattern = 'href=["'']https:\/\/www\.google\.com\/url\?rct=j&(?:amp;)?sa=t&(?:amp;)?url=(?<url>[^&''"]+)[^''"]*["'']\s*[^>]*>(?<title>.*?)<\/a>'
            $matches = [regex]::Matches($html, $regexPattern)
            
            Log-Msg "Processing alert email Subject: '$subject' - Found $($matches.Count) items"
            
            for ($i = 0; $i -lt $matches.Count; $i++) {
                $m = $matches[$i]
                $rawUrl = $m.Groups['url'].Value
                $url = [Uri]::UnescapeDataString($rawUrl)
                
                # Check for query text format / strip tags
                $title = $m.Groups['title'].Value -replace '<[^>]+>', ''
                $title = [System.Net.WebUtility]::HtmlDecode($title).Trim()
                
                # Extract surrounding text as snippet (range-based between this match and next)
                $startIdx = $m.Index + $m.Length
                $endIdx = $html.Length
                if ($i -lt $matches.Count - 1) {
                    $endIdx = $matches[$i+1].Index
                }
                
                $block = $html.Substring($startIdx, $endIdx - $startIdx)
                $block = $block -replace '(?s)<style.*?>.*?<\/style>', ''
                $block = $block -replace '(?s)<script.*?>.*?<\/script>', ''
                
                # Strip all HTML tags
                $cleanText = $block -replace '<[^>]+>', ' '
                $cleanText = [System.Net.WebUtility]::HtmlDecode($cleanText)
                $cleanText = $cleanText -replace '\s+', ' '
                $cleanText = $cleanText.Trim()
                
                # Parse source/publisher name and snippet from text
                $source = "Google Alerts"
                $snippet = $cleanText
                
                if ($cleanText -match '^(.+? - \d+ (?:hours?|days?|mins?|weeks?) ago)\s+(.*)$') {
                    $source = $Matches[1].Trim()
                    $snippet = $Matches[2].Trim()
                } elseif ($cleanText -match '^(.+?)\s+-\s+(.*)$') {
                    # General separator fallback
                    $source = $Matches[1].Trim()
                    $snippet = $Matches[2].Trim()
                }
                
                # Shorten snippet if too long
                if ($snippet.Length -gt 400) {
                    $snippet = $snippet.Substring(0, 397) + "..."
                }
                
                # Deduce Company name from Title
                $company = $title
                if ($title -match '^([^:|:-]+)[:|-]') {
                    $company = $Matches[1].Trim()
                } else {
                    # Fallback to the first 4 words
                    $words = $title -split '\s+'
                    if ($words.Count -gt 4) {
                        $company = ($words[0..3] -join " ")
                    }
                }
                
                # Check duplicates in leads list (by url and company)
                $duplicate = $leads | Where-Object { $_.url -eq $url -and $_.company -eq $company }
                if ($duplicate) {
                    continue
                }
                
                # Create lead object
                $rawLead = [PSCustomObject]@{
                    id = [Guid]::NewGuid().ToString()
                    company = $company
                    title = $title
                    url = $url
                    snippet = $snippet
                    source = $source
                    dateFound = $dateFound
                    status = "New"
                    notes = ""
                }
                
                # Score Lead
                $scoredLead = Score-Lead $rawLead $settings.icp
                $leads += $scoredLead
                $newCount++
            }
        }
        
        # Save scored leads and sync state
        Save-Leads $leads
        
        $settings.syncState.lastSyncTime = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Save-Settings $settings
        
        Log-Msg "Gmail sync complete. Saved $newCount new leads."
        return $newCount
    } catch {
        Log-Msg "Gmail sync failed: $_"
        return 0
    }
}

# Sends Daily Digest via SMTP Client
function Send-DailyDigest {
    $settings = Get-Settings
    $smtp = $settings.smtp
    
    if (-not $smtp.host -or -not $smtp.username -or -not $smtp.password -or -not $smtp.toEmail) {
        Log-Msg "SMTP is not fully configured. Daily Digest email skipped."
        return $false
    }
    
    Log-Msg "Preparing to send Daily Lead Digest..."
    
    # Filter leads added in the last 24 hours
    $leads = Get-Leads
    $nowDate = Get-Date
    
    $newLeads = @()
    foreach ($lead in $leads) {
        if ($lead.dateFound -ne "Never" -and $lead.status -eq "New") {
            try {
                $foundTime = [DateTime]::Parse($lead.dateFound)
                if ($nowDate.Subtract($foundTime).TotalHours -le 24) {
                    $newLeads += $lead
                }
            } catch {}
        }
    }
    
    # Take top 10 leads ordered by overall score desc
    $topLeads = $newLeads | Sort-Object overallScore -Descending | Select-Object -First 10
    
    if ($topLeads.Count -eq 0) {
        Log-Msg "No new leads found in the last 24 hours. Daily digest email not sent."
        $settings.syncState.lastDigestDate = $nowDate.ToString("yyyy-MM-dd")
        Save-Settings $settings
        return $true
    }
    
    # Build HTML Email
    $emailBody = @"
<html>
<head>
  <style>
    body { font-family: 'Inter', Arial, sans-serif; color: #1f2937; background-color: #f9fafb; margin: 0; padding: 20px; }
    .container { max-width: 600px; margin: 0 auto; background-color: #ffffff; border: 1px solid #e5e7eb; border-radius: 12px; padding: 24px; box-shadow: 0 1px 3px rgba(0,0,0,0.1); }
    .header { border-bottom: 1px solid #f3f4f6; padding-bottom: 16px; margin-bottom: 20px; }
    .title { font-size: 20px; font-weight: bold; color: #111827; margin: 0; }
    .subtitle { font-size: 14px; color: #6b7280; margin: 4px 0 0 0; }
    .lead-card { border: 1px solid #f3f4f6; border-radius: 8px; padding: 16px; margin-bottom: 16px; background-color: #fafafa; }
    .lead-header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 8px; }
    .lead-company { font-size: 16px; font-weight: 600; color: #1f2937; margin: 0; }
    .lead-score { background-color: #2563eb; color: #ffffff; font-size: 12px; font-weight: bold; padding: 2px 8px; border-radius: 9999px; }
    .lead-reason { font-size: 13px; color: #4b5563; margin: 8px 0; font-style: italic; }
    .lead-link { font-size: 13px; color: #2563eb; text-decoration: none; font-weight: 500; }
    .footer { font-size: 12px; color: #9ca3af; text-align: center; margin-top: 24px; padding-top: 16px; border-top: 1px solid #f3f4f6; }
  </style>
</head>
<body>
  <div class="container">
    <div class="header">
      <h1 class="title">SignalCRM Daily Digest</h1>
      <p class="subtitle">Here are the top $($topLeads.Count) sales leads matching your ICP from the last 24 hours.</p>
    </div>
"@
    
    foreach ($lead in $topLeads) {
        $emailBody += @"
    <div class="lead-card">
      <div class="lead-header">
        <h2 class="lead-company">$($lead.company)</h2>
        <span class="lead-score">Score: $($lead.overallScore)/10</span>
      </div>
      <p style="margin: 0; font-size: 14px; color: #374151; font-weight: 500;">$($lead.title)</p>
      <p class="lead-reason">Reason: $($lead.matchReason)</p>
      <a class="lead-link" href="$($lead.url)" target="_blank">View Original Source &rarr;</a>
    </div>
"@
    }
    
    $emailBody += @"
    <div class="footer">
      Sent automatically by SignalCRM local background runner.<br>
      Open your dashboard on http://localhost:8000 to manage these leads.
    </div>
  </div>
</body>
</html>
"@

    try {
        $client = New-Object System.Net.Mail.SmtpClient($smtp.host, $smtp.port)
        $client.EnableSsl = $smtp.useSsl
        $client.Credentials = New-Object System.Net.NetworkCredential($smtp.username, $smtp.password)
        
        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($smtp.fromEmail)
        $mail.To.Add($smtp.toEmail)
        $mail.Subject = "SignalCRM Daily Digest - $($topLeads.Count) New Leads Found!"
        $mail.Body = $emailBody
        $mail.IsBodyHtml = $true
        
        $client.Send($mail)
        Log-Msg "Daily Digest email sent successfully!"
        
        $settings.syncState.lastDigestDate = $nowDate.ToString("yyyy-MM-dd")
        Save-Settings $settings
        return $true
    } catch {
        Log-Msg "Failed to send Daily Digest: $_"
        return $false
    }
}

# Sends a basic test email to verify SMTP configuration
function Send-TestEmail {
    $settings = Get-Settings
    $smtp = $settings.smtp
    
    if (-not $smtp.host -or -not $smtp.username -or -not $smtp.password -or -not $smtp.toEmail) {
        return "SMTP configuration is incomplete."
    }
    
    try {
        $client = New-Object System.Net.Mail.SmtpClient($smtp.host, $smtp.port)
        $client.EnableSsl = $smtp.useSsl
        $client.Credentials = New-Object System.Net.NetworkCredential($smtp.username, $smtp.password)
        
        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($smtp.fromEmail)
        $mail.To.Add($smtp.toEmail)
        $mail.Subject = "SignalCRM - SMTP Connection Test"
        $mail.Body = "<h3>SMTP Connected!</h3><p>Your local SignalCRM app successfully sent this test email. Daily digests are configured correctly!</p>"
        $mail.IsBodyHtml = $true
        
        $client.Send($mail)
        Log-Msg "SMTP Test Email sent successfully!"
        return "OK"
    } catch {
        Log-Msg "SMTP Test Email failed: $_"
        return $_.ToString()
    }
}

# Periodic Background Loop Worker Task
function Run-BackgroundJobs {
    $settings = Get-Settings
    if (-not $settings) { return }
    
    # 1. Background Sync (Every 2 Hours)
    if ($settings.googleOauth.refreshToken) {
        $now = Get-Date
        $lastSync = $settings.syncState.lastSyncTime
        $shouldSync = $false
        
        if ($lastSync -eq "Never") {
            $shouldSync = $true
        } else {
            try {
                $lastTime = [DateTime]::Parse($lastSync)
                if ($now.Subtract($lastTime).TotalHours -ge 2) {
                    $shouldSync = $true
                }
            } catch {
                $shouldSync = $true
            }
        }
        
        if ($shouldSync) {
            Sync-Alerts
        }
    }
    
    # 2. Daily Digest email check (Morning: 8:00 AM - 9:00 AM)
    if ($settings.smtp.username -and $settings.smtp.password -and $settings.smtp.toEmail) {
        $now = Get-Date
        $todayDateString = $now.ToString("yyyy-MM-dd")
        $lastDigest = $settings.syncState.lastDigestDate
        
        # Check if hour is 8 or 9, and digest was not sent today
        if (($now.Hour -eq 8 -or $now.Hour -eq 9) -and ($lastDigest -ne $todayDateString)) {
            Send-DailyDigest
        }
    }
}

# Processes HTTP request context and serves responses
function Handle-Request ($context) {
    $request = $context.Request
    $response = $context.Response
    
    # Enable CORS for local testing/access
    $response.Headers.Add("Access-Control-Allow-Origin", "*")
    $response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS, PUT, DELETE")
    $response.Headers.Add("Access-Control-Allow-Headers", "Content-Type, Authorization")
    
    if ($request.HttpMethod -eq "OPTIONS") {
        $response.StatusCode = 200
        $response.Close()
        return
    }
    
    $path = $request.Url.AbsolutePath
    Log-Msg "Request: $($request.HttpMethod) $path"
    
    # REST API endpoints
    if ($path -eq "/api/leads") {
        if ($request.HttpMethod -eq "GET") {
            $leads = Get-Leads
            $json = $leads | ConvertTo-Json -Depth 5
            Send-JsonResponse $context $json "application/json"
        }
    }
    elseif ($path -eq "/api/leads/update") {
        if ($request.HttpMethod -eq "POST") {
            $body = Get-RequestBody $request
            $update = $body | ConvertFrom-Json
            
            $leads = Get-Leads
            $updated = $false
            foreach ($lead in $leads) {
                if ($lead.id -eq $update.id) {
                    $lead.status = $update.status
                    $lead.notes = $update.notes
                    $updated = $true
                    break
                }
            }
            
            if ($updated) {
                Save-Leads $leads
                Send-JsonResponse $context '{"status":"success"}' "application/json"
            } else {
                Send-ErrorResponse $context 404 "Lead not found"
            }
        }
    }
    elseif ($path -eq "/api/leads/delete") {
        if ($request.HttpMethod -eq "POST") {
            $body = Get-RequestBody $request
            $deleteReq = $body | ConvertFrom-Json
            
            $leads = Get-Leads
            $filteredLeads = $leads | Where-Object { $_.id -ne $deleteReq.id }
            Save-Leads $filteredLeads
            Send-JsonResponse $context '{"status":"success"}' "application/json"
        }
    }
    elseif ($path -eq "/api/settings") {
        if ($request.HttpMethod -eq "GET") {
            $settings = Get-Settings
            $json = $settings | ConvertTo-Json -Depth 5
            Send-JsonResponse $context $json "application/json"
        }
        elseif ($request.HttpMethod -eq "POST") {
            $body = Get-RequestBody $request
            $newSettings = $body | ConvertFrom-Json
            
            $settings = Get-Settings
            
            # Record if Keywords/ICP changed to trigger scoring update
            $icpChanged = $false
            if ($settings.icp -and $newSettings.icp) {
                $oldIcpJson = $settings.icp | ConvertTo-Json -Depth 5
                $newIcpJson = $newSettings.icp | ConvertTo-Json -Depth 5
                if ($oldIcpJson -ne $newIcpJson) {
                    $icpChanged = $true
                }
            }
            
            # Apply settings (keep tokens if they aren't explicitly provided in update)
            if ($newSettings.googleOauth.clientId) { $settings.googleOauth.clientId = $newSettings.googleOauth.clientId }
            if ($newSettings.googleOauth.clientSecret) { $settings.googleOauth.clientSecret = $newSettings.googleOauth.clientSecret }
            if ($newSettings.googleOauth.refreshToken) { $settings.googleOauth.refreshToken = $newSettings.googleOauth.refreshToken }
            
            if ($newSettings.icp) { $settings.icp = $newSettings.icp }
            if ($newSettings.smtp) { $settings.smtp = $newSettings.smtp }
            
            Save-Settings $settings
            
            # If ICP configuration changed, re-score all existing leads
            if ($icpChanged) {
                Log-Msg "ICP criteria updated. Re-scoring existing leads database..."
                $leads = Get-Leads
                $updatedLeads = @()
                foreach ($lead in $leads) {
                    $updatedLeads += Score-Lead $lead $settings.icp
                }
                Save-Leads $updatedLeads
                Log-Msg "Database re-scoring completed."
            }
            
            Send-JsonResponse $context '{"status":"success"}' "application/json"
        }
    }
    elseif ($path -eq "/api/sync") {
        if ($request.HttpMethod -eq "POST") {
            $newLeadsCount = Sync-Alerts
            Send-JsonResponse $context "{\`"status\`":\`"success\`",\`"count\`":$newLeadsCount}" "application/json"
        }
    }
    elseif ($path -eq "/api/test-email") {
        if ($request.HttpMethod -eq "POST") {
            $result = Send-TestEmail
            if ($result -eq "OK") {
                Send-JsonResponse $context '{"status":"success"}' "application/json"
            } else {
                Send-JsonResponse $context "{\`"status\`":\`"error\`",\`"message\`":\`"$($result -replace '"','\"')\`"}" "application/json"
            }
        }
    }
    # Google OAuth Redirection Callback Handler
    elseif ($path -eq "/oauth2callback") {
        $code = $request.QueryString["code"]
        if ($code) {
            Log-Msg "Received OAuth Authorization Code. Trading for tokens..."
            $settings = Get-Settings
            
            try {
                $body = @{
                    code = $code
                    client_id = $settings.googleOauth.clientId
                    client_secret = $settings.googleOauth.clientSecret
                    redirect_uri = "http://localhost:8000/oauth2callback"
                    grant_type = "authorization_code"
                }
                
                $tokenResponse = Invoke-RestMethod -Uri "https://oauth2.googleapis.com/token" -Method Post -Body $body -ErrorAction Stop
                
                $settings.googleOauth.accessToken = $tokenResponse.access_token
                # refresh_token is only returned if we requested access_type=offline and prompt=consent
                if ($tokenResponse.refresh_token) {
                    $settings.googleOauth.refreshToken = $tokenResponse.refresh_token
                }
                $expiryDate = [DateTime]::UtcNow.AddSeconds($tokenResponse.expires_in)
                $settings.googleOauth.expiry = $expiryDate.ToString("o")
                
                Save-Settings $settings
                Log-Msg "Google Gmail account connected successfully!"
                
                # HTML redirection and auto-close page
                $htmlSuccess = @"
<!DOCTYPE html>
<html>
<head>
  <title>Authentication Successful</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; background-color: #09090b; color: #fafafa; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }
    .card { background-color: #0c0c0f; border: 1px solid #1e1e24; border-radius: 12px; padding: 32px; text-align: center; max-width: 400px; box-shadow: 0 4px 20px rgba(0,0,0,0.5); }
    h1 { color: #10b981; font-size: 24px; margin-top: 0; margin-bottom: 12px; }
    p { color: #a1a1aa; font-size: 14px; line-height: 1.6; margin-bottom: 24px; }
    .btn { background-color: #2563eb; color: white; padding: 10px 20px; border-radius: 6px; border: none; font-size: 14px; font-weight: 500; cursor: pointer; text-decoration: none; transition: background-color 0.2s; }
    .btn:hover { background-color: #1d4ed8; }
  </style>
</head>
<body>
  <div class="card">
    <h1>Authentication Successful!</h1>
    <p>SignalCRM has successfully connected to your Gmail account. You can now close this tab and return to the CRM dashboard to start syncing leads.</p>
    <button class="btn" onclick="window.close()">Close Window</button>
  </div>
  <script>
    try {
      window.opener.postMessage("oauth_success", "*");
    } catch(e) {}
    setTimeout(function() { window.close(); }, 5000);
  </script>
</body>
</html>
"@
                Send-JsonResponse $context $htmlSuccess "text/html"
            } catch {
                Log-Msg "OAuth Exchange failed: $_"
                $htmlError = "<html><body style='font-family:sans-serif; background:#09090b; color:#ef4444; padding:50px;'><h1>OAuth Exchange Failed</h1><p>$($_ | Out-String)</p></body></html>"
                Send-JsonResponse $context $htmlError "text/html"
            }
        } else {
            Send-ErrorResponse $context 400 "Authorization code missing"
        }
    }
    # Static File Server
    else {
        # Default route to index.html
        $filePath = $path
        if ($filePath -eq "/" -or $filePath -eq "") {
            $filePath = "/index.html"
        }
        
        $fullPath = Join-Path $publicDir $filePath
        # Prevent Directory Traversal
        if ($fullPath.StartsWith($publicDir)) {
            if (Test-Path $fullPath -PathType Leaf) {
                $ext = [System.IO.Path]::GetExtension($fullPath).ToLower()
                $contentType = "text/plain"
                switch ($ext) {
                    ".html" { $contentType = "text/html; charset=utf-8"; break }
                    ".css" { $contentType = "text/css; charset=utf-8"; break }
                    ".js" { $contentType = "application/javascript; charset=utf-8"; break }
                    ".json" { $contentType = "application/json; charset=utf-8"; break }
                    ".png" { $contentType = "image/png"; break }
                    ".jpg" { $contentType = "image/jpeg"; break }
                    ".ico" { $contentType = "image/x-icon"; break }
                }
                
                try {
                    $bytes = [System.IO.File]::ReadAllBytes($fullPath)
                    $response.StatusCode = 200
                    $response.ContentType = $contentType
                    $response.ContentLength64 = $bytes.Length
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $response.OutputStream.Close()
                } catch {
                    Send-ErrorResponse $context 500 "Internal Server Error: $_"
                }
            } else {
                Send-ErrorResponse $context 404 "File not found"
            }
        } else {
            Send-ErrorResponse $context 403 "Forbidden"
        }
    }
}

function Get-RequestBody ($request) {
    $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd()
    $reader.Close()
    return $body
}

function Send-JsonResponse ($context, $stringData, $contentType) {
    $response = $context.Response
    $buffer = [System.Text.Encoding]::UTF8.GetBytes($stringData)
    $response.StatusCode = 200
    $response.ContentType = $contentType
    $response.ContentLength64 = $buffer.Length
    $response.OutputStream.Write($buffer, 0, $buffer.Length)
    $response.OutputStream.Close()
}

function Send-ErrorResponse ($context, $statusCode, $message) {
    $response = $context.Response
    $response.StatusCode = $statusCode
    $response.ContentType = "text/plain"
    $buffer = [System.Text.Encoding]::UTF8.GetBytes($message)
    $response.ContentLength64 = $buffer.Length
    $response.OutputStream.Write($buffer, 0, $buffer.Length)
    $response.OutputStream.Close()
}

# Start HttpListener
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:8000/")
$listener.Prefixes.Add("http://127.0.0.1:8000/")

try {
    $listener.Start()
    Log-Msg "SignalCRM Backend started!"
    Log-Msg "Server listening on http://localhost:8000/"
    Log-Msg "Press Ctrl+C to terminate..."
    
    # Run loop
    while ($listener.IsListening) {
        $contextResult = $listener.BeginGetContext($null, $null)
        
        # Check every 500ms for incoming connections, otherwise execute background jobs
        if ($contextResult.AsyncWaitHandle.WaitOne(500)) {
            $context = $listener.EndGetContext($contextResult)
            Handle-Request $context
        } else {
            # Execute background check (sync alerts, email digest)
            Run-BackgroundJobs
        }
    }
} catch {
    Log-Msg "Failed to start HttpListener: $_"
} finally {
    if ($listener) {
        $listener.Stop()
        $listener.Close()
        Log-Msg "Server shutdown complete."
    }
}
