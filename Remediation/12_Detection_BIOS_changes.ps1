<#
_author_ = Sven Riebe <sven_riebe@Dell.com>
_twitter_ = @SvenRiebe
_version_ = 1.0.0
_Dev_Status_ = Test
Copyright © 2026 Dell Inc. or its subsidiaries. All Rights Reserved.

No implied support and test in test environment/device before using in any production environment.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at
    http://www.apache.org/licenses/LICENSE-2.0
Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
#>

<#Version Changes

1.0.0   inital version

#>

<#
.Synopsis
   Script to monitor BIOS changes on Dell devices.
.DESCRIPTION
   This PowerShell script is designed to monitor BIOS settings on Dell devices
   and detect unauthorized changes. It uses the Dell CIM Interface to scan BIOS settings and compares
   them against a saved baseline profile.

   The script performs the following:
   - Scans current BIOS settings using CIM Interface (EnumerationAttribute, StringAttribute, IntegerAttribute, CollectionAttribute)
   - Compares current settings against a saved baseline profile (stored in $env:SystemDrive\Dell\BIOS\Baseline\BIOSProfile_Baseline.json)
   - Checks compliance against defined BIOS settings (e.g., ChasIntrusion, kbdBacklightTimeoutAc, PowerWarn, AllowBiosDowngrade)
   - Automatically updates the baseline when new BIOS settings are detected (e.g., after BIOS updates)
   - Generates a BIOSChanges JSON file when changes are detected for the remediation script

   Exit Codes:
   - 0: No changes detected or baseline created successfully
   - 1: BIOS changes detected or script error

   Output Format for Intune:
   - |No baseline profile found| - First run, baseline created
   - |No changes| - No BIOS changes detected
   - |Changes detected| - BIOS changes detected (details in ~~~~)
   - |Compliance Setting not found| - Compliance attribute not available
   - |Changes & Compliance issue| - Both changes and compliance issues detected
   - |Script Error| - Script execution error

   Usage: Deployed as Intune Detection script (paired with remediation script)

.EXAMPLE
   First run - no baseline exists:
   .\12_Detection_BIOS_changes.ps1
   Output: |No baseline profile found|
   Action: Creates baseline profile at $env:SystemDrive\Dell\BIOS\Baseline\BIOSProfile_Baseline.json

.EXAMPLE
   No changes detected:
   .\12_Detection_BIOS_changes.ps1
   Output: |No changes|
   Action: Returns exit code 0, no remediation needed

.EXAMPLE
   BIOS changes detected:
   .\12_Detection_BIOS_changes.ps1
   Output: |Changes detected| ~~BIOS changes detected: {...}~~
   Action: Returns exit code 1, triggers remediation script

.EXAMPLE
   Compliance violation:
   .\12_Detection_BIOS_changes.ps1
   Output: |Compliance Setting not found| ~~Following Compliance Settings not available: ...~~
   Action: Returns exit code 1, indicates compliance issue
#>

Set-StrictMode -Version Latest

#########################################################################################################
####                                    Variable Section                                             ####
#########################################################################################################

$BIOSClasses = @(
                    "EnumerationAttribute",
                    "StringAttribute",
                    "IntegerAttribute"
                )

# Compliance settings that override any current profile settings
# Format: Class, AttributeName, ExpectedValue
$BIOSComplianceSettings = @(
                                @{ Class = "EnumerationAttribute"; AttributeName = "ChasIntrusion"; Value = "SilentEnable" },
                                @{ Class = "EnumerationAttribute"; AttributeName = "kbdBacklightTimeoutAc"; Value = "15s" },
                                @{ Class = "EnumerationAttribute"; AttributeName = "PowerWarn"; Value = "Disabled" },
                                @{ Class = "EnumerationAttribute"; AttributeName = "AllowBiosDowngrade"; Value = "Enabled"},
                                @{ Class = "EnumerationAttribute"; AttributeName = "AutoOSRecoveryThreshold"; Value = "2"},
                                @{ Class = "StringAttribute"; AttributeName = "Asset"; Value = "Dell"}
                            )

# Protected baseline directory for the oldest profile
$BIOSBaselineDir = "$env:SystemDrive\Dell\BIOS\Baseline"
$BIOSBaselineFile = Join-Path -Path $BIOSBaselineDir -ChildPath "BIOSProfile_Baseline.json"

# Program Section variables
$BIOSChangeResult = $null
$MissingComplianceSettings = $null
$MissingAttributes = $null
$StatusResult = $null
$hasSufficientPrivileges = $null
$isCompatible = $null
$ChangesAttributes = $null
$NewAttributes = $null

#########################################################################################################
####                                    Cleanup Function                                           ####
#########################################################################################################
function Clear-ScriptVariable
    {
        <#
            .SYNOPSIS
            Cleans up global script variables to prevent reuse of values from previous script runs.
            .DESCRIPTION
            Removes all global script variables defined at the beginning of the script.
        #>
        Remove-Variable -Name BIOSClasses, BIOSComplianceSettings, BIOSBaselineDir, BIOSBaselineFile, MissingComplianceSettings, MissingAttributes, StatusResult, hasSufficientPrivileges, isCompatible, ChangesAttributes, NewAttributes -ErrorAction SilentlyContinue -Scope Script
    }

#########################################################################################################
####                                    Function Section                                             ####
#########################################################################################################

function Test-DellBIOSCompatibility
    {
        <#
        .SYNOPSIS
            Tests if the device supports Dell BIOS CIM Interface.

        .DESCRIPTION
            This function checks if the Dell BIOS CIM Namespace and required classes exist.
            Returns $true if compatible, $false if not supported.

        .OUTPUTS
            Boolean indicating compatibility status.
        #>
        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        $NamespaceExists = $null
        $ClassExists = $null
        $NamespaceName = "root/DCIM/SYSMAN/biosattributes"

        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        try
            {
                # Check if Dell BIOS CIM Namespace exists
                $NamespaceExists = Get-CimClass -Namespace $NamespaceName -ErrorAction SilentlyContinue

                if ($null -eq $NamespaceExists)
                    {
                        Write-Verbose "Dell BIOS CIM Namespace not found: $NamespaceName" -Verbose
                        return $false
                    }

                # Check if required classes exist
                foreach ($Class in $BIOSClasses)
                    {
                        $ClassExists = Get-CimInstance -Namespace $NamespaceName -ClassName $Class -ErrorAction SilentlyContinue

                        if ($null -eq $ClassExists)
                            {
                                Write-Verbose "Dell BIOS CIM Class not found: $Class" -Verbose
                                # Class defect is acceptable, continue checking other classes
                            }
                    }

                # Namespace exists = compatible
                return $true
            }
        catch
            {
                Write-Verbose "Error checking Dell BIOS compatibility: $_" -Verbose
                return $false
            }
    }

function Test-ScriptContext
    {
        <#
        .SYNOPSIS
            Tests if the script is running with sufficient privileges (Admin or System context).

        .DESCRIPTION
            This function checks if the current script context is Administrator or System.
            Returns $true if running with sufficient privileges, $false if running as standard user.

        .OUTPUTS
            Boolean indicating if script has sufficient privileges.
        #>
        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        $currentPrincipal = $null
        $principal = $null
        $isAdmin = $false
        $isSystem = $false

        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        try
            {
                $currentPrincipal = [Security.Principal.WindowsIdentity]::GetCurrent()
                $principal = New-Object Security.Principal.WindowsPrincipal($currentPrincipal)
                $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                $isSystem = $currentPrincipal.Name -eq "SYSTEM"

                if ($isAdmin -or $isSystem)
                    {
                        Write-Verbose "Script running with sufficient privileges (Admin: $isAdmin, System: $isSystem)" -Verbose
                        return $true
                    }
                else
                    {
                        Write-Verbose "Script running as standard user - insufficient privileges" -Verbose
                        return $false
                    }
            }
        catch
            {
                Write-Verbose "Error checking script context: $_" -Verbose
                return $false
            }
    }

function Get-BIOSStatus
    {
        <#
            .SYNOPSIS
            This function scans BIOS settings by CIM Interface and save this profile for checking changes.
            .DESCRIPTION
            PowerShell script to detect BIOS changes by comparing current settings with a saved baseline.
        #>

        #########################################################################################################
        ####                                    Variable Section                                             ####
        #########################################################################################################
        $BIOSData = @{}
        $Instances = $null
        $UniqueInstances = $null
        $Date = $null
        $FileName = $null
        $BaselineExists = $false
        $ProfilePath = $null
        $File = $null

        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        foreach ($Class in $BIOSClasses)
            {
                try
                    {
                        $Instances = Get-CimInstance -ClassName $Class -Namespace "root/dcim/sysman/biosattributes" -ErrorAction Stop

                        # Remove duplicate attributes (keep first occurrence only)
                        $UniqueInstances = $Instances | Group-Object -Property AttributeName | ForEach-Object { $_.Group | Select-Object -First 1 }

                        $BIOSData[$Class] = $UniqueInstances | Select-Object * | ConvertTo-Json -Depth 3
                    }
                catch
                    {
                        Write-Warning "Failed to query class ${Class}: $_"
                        # Don't add null to BIOSData - skip this class
                    }
            }

        $Date = Get-Date -Format "yyyyMMdd_HHmmss"
        $FileName = "BIOSProfile${Date}.json"

        # Check if baseline file already exists
        New-Directory -Path $BIOSBaselineDir | Out-Null
        $BaselineExists = Test-Path -Path $BIOSBaselineFile -ErrorAction SilentlyContinue

        if ($BaselineExists)
            {
                # Baseline exists, save to temp with timestamp
                $ProfilePath = Join-Path -Path $env:TEMP -ChildPath $FileName
            }
        else
            {
                # No baseline, save to baseline directory as BIOSProfile_Baseline.json (no timestamp)
                $ProfilePath = $BIOSBaselineFile
            }

        $BIOSData | ConvertTo-Json -Depth 5 | Out-File -FilePath $ProfilePath -Encoding UTF8

        # If saved to baseline directory, make it read-only
        if ($ProfilePath -like "$BIOSBaselineDir*")
            {
                $File = Get-Item -Path $ProfilePath
                $File.IsReadOnly = $true
            }

        return $ProfilePath
    }

function New-Directory
    {
        [CmdletBinding(SupportsShouldProcess = $true)]
        [OutputType([bool])]
        param (
                    [Parameter(Mandatory = $true)][string]$Path
                )

        <#
            .SYNOPSIS
                Creates a directory if it does not already exist.

            .DESCRIPTION
                This function checks if a specified directory path exists. If the directory
                does not exist, it creates it. Returns true if the directory exists or was
                successfully created, false otherwise.

            .PARAMETER Path
                The path to the directory to check/create.

            .EXAMPLE
                New-Directory -Path "C:\Temp\DellSA"
        #>
        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        # No local variables needed

        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        if (Test-Path -Path $Path -PathType Container)
            {
                # Directory already exists
                return $true
            }
        else
            {
                if ($PSCmdlet.ShouldProcess($Path, "Create directory"))
                    {
                        try
                            {
                                # Create the directory
                                New-Item -Path $Path -ItemType Directory -ErrorAction Stop | Out-Null
                                return $true
                            }
                        catch
                            {
                                # Failed to create directory
                                Write-Warning "Failed to create directory: $Path"
                                return $false
                            }
                    }
                else
                    {
                        return $false
                    }
            }
    }

function Test-FileAccessible
    {
        param (
                    [Parameter(Mandatory = $true)][string]$FilePath
                )

        <#
            .SYNOPSIS
                Tests if a file is accessible and exists.

            .DESCRIPTION
                This function checks if a specified file path exists and is accessible.
                It returns true if the file is found and accessible, false otherwise.

            .PARAMETER FilePath
                The path to the file to check for accessibility.

            .EXAMPLE
                Test-FileAccessible -FilePath "C:\Program Files\Dell\SupportAssist\Bin\supportassist.exe"
        #>
        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        # No local variables needed

        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        # Check if the file exists
        if (Test-Path -Path $FilePath -PathType Leaf)
            {
                try
                    {
                        # Test if the file is accessible by attempting to get its properties
                        Get-Item -Path $FilePath -ErrorAction Stop | Out-Null
                        return $true
                    }
                catch
                    {
                        # File exists but is not accessible
                        return $false
                    }
            }
        else
            {
                # File does not exist
                return $false
            }
    }

function Compare-BIOSChange
    {
        <#
            .SYNOPSIS
            This function compares current BIOS status with baseline profile and compliance settings.
            .DESCRIPTION
            Compares Get-BIOSStatus results with the oldest baseline profile and compliance settings.
            Returns a custom object with:
            - Result: The result path or "No changes"
            - MissingComplianceSettings: Array of missing compliance settings
        #>

        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        $SavedProfile = $null
        $CurrentProfilePath = $null
        $CurrentData = $null
        $Changes = @{}
        $Class = $null
        $ExpectedValue = $null
        $CurrentItem = $null
        $CurrentValue = $null
        $Date = $null
        $CurrentItem = $null
        $CurrentValue = $null
        $Date = $null
        $File = $null
        $BIOSTempProfiles = $null
        $NewAttributes = @{}
        $ExportObject = @{}
        $SettingsLookup = @{}
        $KnownNewSettings = @{}
        $Changes = $null
        $NewSettings = @{}
        $MissingComplianceSettings = @()
        $BaselineLookup = @{}


        #########################################################################################################
        ####                                   Function Program Section                                      ####
        #########################################################################################################
        try {
                # validation if current Profile was created by Function Get-BIOSStatus. And if not run Get-BIOSStatus to get a fresh Profile of a device
                $BIOSTempProfiles = Get-ChildItem -Path $env:TEMP | Where-Object {$_.Name -like 'BIOSProfile*.json' -and $_.LastWriteTime -ge (Get-Date).AddDays(-7)} | Sort-Object LastWriteTime -Descending | Select-Object -First 1

                If ($null -eq $BIOSTempProfiles)
                    {
                        Write-Verbose "No current BIOS state found and create a new now" -Verbose
                        $CurrentProfilePath = Get-BIOSStatus
                    }
                else
                    {
                        $CurrentProfilePath = $BIOSTempProfiles.FullName
                    }

                # Get Content as-is and to-be
                $CurrentData = Get-Content -Path $CurrentProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
                $SavedProfile = Get-Content -Path $BIOSBaselineFile -Raw -Encoding UTF8 | ConvertFrom-Json

                # check if datas are available
                If($Null -eq $CurrentData)
                    {
                        return [PSCustomObject]@{
                                                    Result = $false
                                                    ChangeSettings = $Changes
                                                    MissingComplianceSettings = $MissingComplianceSettings
                                                    NewSettings = $NewSettings
                                                }
                    }

                If($Null -eq $SavedProfile)
                    {
                        return [PSCustomObject]@{
                                                    Result = $false
                                                    ChangeSettings = $Changes
                                                    MissingComplianceSettings = $MissingComplianceSettings
                                                    NewSettings = $NewSettings
                                                }
                    }

                # compare both files and report the gaps between both JSON files
                # validation check if the BIOSProfile_Baseline.json having more than on dataset with take the first one to have data from the first run
                if ($SavedProfile -is [array])
                    {
                        $SavedProfile = $SavedProfile[0]
                    }

                # create lookup tables from JSON files for compare
                # BaseProfile
                # =====================================================================
                # Build Settings Lookup
                # Priority:
                # Mandatory (Compliance)
                # Profile   (Baseline)
                # Discovered(NewSettings)
                # =====================================================================

                # Baseline
                foreach ($Class in $BIOSClasses)
                    {
                        foreach ($Item in ($SavedProfile.$Class | ConvertFrom-Json))
                            {
                                $BaselineLookup[$Item.AttributeName] = @{
                                                                            Class         = $Class
                                                                            ExpectedValue = $Item.CurrentValue
                                                                            Status        = 'Profile'
                                                                        }
                            }
                    }

                foreach ($AttributeName in $BaselineLookup.Keys)
                    {
                        $SettingsLookup[$AttributeName] = $BaselineLookup[$AttributeName]
                    }


                # Load latest NewSettings file
                $NewSettingsFiles = Get-ChildItem -Path $BIOSBaselineDir -ErrorAction SilentlyContinue | Where-Object {$_.Name -like "BIOSNewSettings_*.json"}

                foreach ($File in $NewSettingsFiles)
                    {
                        $KnownNewSettings = Get-Content -Path $File.FullName -Raw -Encoding UTF8 | ConvertFrom-Json

                        foreach ($Item in $KnownNewSettings)
                            {
                                if (-not $SettingsLookup.ContainsKey($Item.AttributeName))
                                    {
                                        $SettingsLookup[$Item.AttributeName] = @{
                                                                                    Class         = $Item.Class
                                                                                    ExpectedValue = $Item.Value
                                                                                    Status        = 'Discovered'
                                                                                }
                                    }
                            }
                    }

                # Compliance overrides all
                foreach ($Compliance in $BIOSComplianceSettings)
                    {
                        if ($SettingsLookup.ContainsKey($Compliance.AttributeName))
                            {
                                $SettingsLookup[$Compliance.AttributeName] = @{
                                                                                    Class         = $Compliance.Class
                                                                                    ExpectedValue = $Compliance.Value
                                                                                    Status        = 'Mandatory'
                                                                                }
                            }
                        else
                            {
                                $MissingComplianceSettings += [PSCustomObject]@{
                                                                                    Class         = $Compliance.Class
                                                                                    AttributeName = $Compliance.AttributeName
                                                                                    ExpectedValue = $Compliance.Value
                                                                                    Status        = 'Missing'
                                                                                }
                            }
                    }

                # compare Baseline/Compliance/New with Current Profile
                $Changes = foreach ($Class in $BIOSClasses)
                    {
                        foreach ($CurrentItem in ($CurrentData.$Class | ConvertFrom-Json))
                            {
                                if ($SettingsLookup.ContainsKey($CurrentItem.AttributeName))
                                    {
                                        $Reference = $SettingsLookup[$CurrentItem.AttributeName]

                                        $ExpectedValue = "$($Reference.ExpectedValue)".Trim()
                                        $CurrentValue  = "$($CurrentItem.CurrentValue)".Trim()

                                        if ($ExpectedValue -ne $CurrentValue)
                                        {
                                            [PSCustomObject]@{
                                                Class         = $Class
                                                AttributeName = $CurrentItem.AttributeName
                                                ExpectedValue = $Reference.ExpectedValue
                                                CurrentValue  = $CurrentItem.CurrentValue
                                                Status        = $Reference.Status
                                            }
                                        }
                                    }
                                else
                                    {
                                        $NewSettings += [PSCustomObject]@{
                                                                            Class         = $Class
                                                                            AttributeName = $CurrentItem.AttributeName
                                                                            CurrentValue  = $CurrentItem.CurrentValue
                                                                        }
                                    }
                            }
                    }

                # write change JSON File and New Settings File
                if (@($Changes).Count -gt 0)
                    {
                        $Date = Get-Date -Format "yyyyMMdd_HHmmss"
                        $ChangesPath = Join-Path $BIOSBaselineDir "BIOSChanges_$Date.json"

                        $Changes | Group-Object Class | ForEach-Object { $ExportObject[$_.Name] = @($_.Group | ForEach-Object {[PSCustomObject]@{
                                                                                                                                                    AttributeName   = $_.AttributeName
                                                                                                                                                    ExpectedValue   = $_.ExpectedValue
                                                                                                                                                    CurrentValue    = $_.CurrentValue
                                                                                                                                                    ComplianceCheck = ($_.Status -eq "Mandatory" -or $_.Status -eq "Profile")
                                                                                                                                                }
                                                                                                                                })
                                                                        }

                        $ExportObject | ConvertTo-Json -Depth 10 | Set-Content -Path $ChangesPath -Encoding UTF8

                        Write-Verbose "Changes exported to $ChangesPath" -Verbose
                    }

                # create a file for new setttings in the case the BIOS Update shows some new ones which are not part of the first Profile
                if ($NewSettings.Count -gt 0)
                    {
                        $Date = Get-Date -Format "yyyyMMdd_HHmmss"

                        $NewSettingsPath = Join-Path `
                            -Path $BIOSBaselineDir `
                            -ChildPath "BIOSNewSettings_$Date.json"

                        $NewAttributes = foreach ($Item in $NewSettings)
                            {
                                [PSCustomObject]@{
                                                    Class         = $Item.Class
                                                    AttributeName = $Item.AttributeName
                                                    Value         = $Item.CurrentValue
                                                }
                            }

                        $NewAttributes | ConvertTo-Json -Depth 10 | Set-Content -Path $NewSettingsPath -Encoding UTF8
                    }

                return [PSCustomObject]@{
                                            Result = $true
                                            ChangeSettings = $Changes
                                            MissingComplianceSettings = $MissingComplianceSettings
                                            NewSettings = $NewSettings
                                        }
            }
        catch
            {
                Write-Warning "Error comparing BIOS changes: $($_.Exception.Message)"
                return [PSCustomObject]@{
                                            Result = "Error"
                                            ChangeSettings = $Changes
                                            MissingComplianceSettings = $MissingComplianceSettings
                                            NewSettings = $NewSettings
                                        }
            }
    }
#########################################################################################################
####                                    Program Section                                             ####
#########################################################################################################
try
    {
        # Context Check
        $hasSufficientPrivileges = Test-ScriptContext

        if ($hasSufficientPrivileges -eq $false)
            {
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Error -EventId 11 -Message "Script requires Administrator or System context - running as standard user" -ErrorAction SilentlyContinue
                Write-Output "|Insufficient privileges|"
                Write-Output "~~Script requires Administrator or System context - running as standard user~~"
                Clear-ScriptVariable
                Exit 1
            }

        #### generate Logging Resources
        try
            {
                [System.Diagnostics.EventLog]::CreateEventSource("BIOSDetection", "Dell")
                Write-Verbose "Event source BIOSDetection created for log Dell." -Verbose
            }
        catch
            {
                Write-Verbose "Event source BIOSDetection exist." -Verbose
            }

        # Compatibility Check
        $isCompatible = Test-DellBIOSCompatibility

        if ($isCompatible -eq $false)
            {
                # write eventlog
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Warning -EventId 13 -Message "Dell BIOS CIM Interface not available - device not supported" -ErrorAction SilentlyContinue

                Write-Output "|Not compatible|"
                Write-Output "~~Dell BIOS CIM Interface not available - device not supported~~"
                Clear-ScriptVariable
                Exit 0
            }

        # get latest BIOS compare the BIOS changes on profile
        # check for BIOSProfile_Baseline and create a status file
        $StatusResult = Get-BIOSStatus

        If ($null -eq $StatusResult)
            {
                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Error -EventId 11 -Message "BIOS Profile File can not be created" -ErrorAction SilentlyContinue

                Write-Output "|No BIOS Profile|"
                Write-Output "~~BIOS Profile failed to create~~"
                Clear-ScriptVariable
                Exit 1
            }
        else
            {
                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType information -EventId 10 -Message "BIOS Profile File is created successfull" -ErrorAction SilentlyContinue
                Write-Verbose "BIOS Status file created: $StatusResult" -Verbose
            }



        $BIOSChangeResult = Compare-BIOSChange
        $MissingComplianceSettings = $BIOSChangeResult.MissingComplianceSettings

        # consolen und eventlog results
        If($BIOSChangeResult.Result -eq $true)
            {
                if($null -ne $BIOSChangeResult.ChangeSettings)
                    {
                        #check if we have other issues too like missings attributes and compliance attributes at the Baseprofile for admin check
                        If($BIOSChangeResult.MissingComplianceSettings.Count -gt 0 -and $BIOSChangeResult.NewSettings.Count -gt 0)
                            {
                                $ChangesAttributes = ($BIOSChangeResult.ChangeSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = Expected: $($_.ExpectedValue), Current: $($_.CurrentValue)"}) -join ", "
                                $NewAttributes = ($BIOSChangeResult.NewSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                $MissingAttributes = ($BIOSChangeResult.MissingComplianceSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $ChangesAttributes - New BIOS Settings found: $NewAttributes - Compliance settings not found on device: $MissingAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|BIOS Changes found and more|"
                                Write-Output "~~BIOS Changes found: $ChangesAttributes - New BIOS Settings found: $NewAttributes - Compliance settings not found on device: $MissingAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        elseif ($BIOSChangeResult.NewSettings.Count -gt 0)
                            {
                                $ChangesAttributes = ($BIOSChangeResult.ChangeSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = Expected: $($_.ExpectedValue), Current: $($_.CurrentValue)"}) -join ", "
                                $NewAttributes = ($BIOSChangeResult.NewSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $ChangesAttributes - New BIOS Settings found: $NewAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|BIOS Changes found and more|"
                                Write-Output "~~BIOS Changes found: $ChangesAttributes - New BIOS Settings found: $NewAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        elseif ($BIOSChangeResult.MissingComplianceSettings.Count -gt 0)
                            {
                                $ChangesAttributes = ($BIOSChangeResult.ChangeSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = Expected: $($_.ExpectedValue), Current: $($_.CurrentValue)"}) -join ", "
                                $MissingAttributes = ($BIOSChangeResult.MissingComplianceSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $ChangesAttributes - Compliance settings not found on device: $MissingAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|BIOS Changes found and more|"
                                Write-Output "~~BIOS Changes found: $ChangesAttributes - Compliance settings not found on device: $MissingAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        else
                            {
                                $ChangesAttributes = $ChangesAttributes = ($BIOSChangeResult.ChangeSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = Expected: $($_.ExpectedValue), Current: $($_.CurrentValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $ChangesAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|BIOS Changes found|"
                                Write-Output "~~BIOS Changes found: $ChangesAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                    }
                else
                    {
                        #check if we have other issues too like missings attributes and compliance attributes at the Baseprofile for admin check
                        If($BIOSChangeResult.MissingComplianceSettings.Count -gt 0 -and $BIOSChangeResult.NewSettings.Count -gt 0)
                            {
                                $NewAttributes = ($BIOSChangeResult.NewSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                $MissingAttributes = ($BIOSChangeResult.MissingComplianceSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $false - New BIOS Settings found: $NewAttributes - Compliance settings not found on device: $MissingAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|Other issues found|"
                                Write-Output "~~BIOS Changes found: $false - New BIOS Settings found: $NewAttributes - Compliance settings not found on device: $MissingAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        elseif ($BIOSChangeResult.NewSettings.Count -gt 0)
                            {
                                $NewAttributes = ($BIOSChangeResult.NewSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $false - New BIOS Settings found: $NewAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|Other issues found|"
                                Write-Output "~~BIOS Changes found: $false - New BIOS Settings found: $NewAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        elseif ($BIOSChangeResult.MissingComplianceSettings.Count -gt 0)
                            {
                                $MissingAttributes = ($BIOSChangeResult.MissingComplianceSettings | ForEach-Object {"$($_.Class): $($_.AttributeName) = $($_.ExpectedValue)"}) -join ", "
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Warning -EventId 13 -Message "BIOS Changes found: $false - Compliance settings not found on device: $MissingAttributes" -ErrorAction SilentlyContinue

                                Write-Output "|Other issues found|"
                                Write-Output "~~BIOS Changes found: $false - Compliance settings not found on device: $MissingAttributes~~"
                                Clear-ScriptVariable
                                Exit 1
                            }
                        else
                            {
                                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType Information -EventId 10 -Message "No BIOS changes detected" -ErrorAction SilentlyContinue
                                Write-Output "|No changes|"
                                Write-Output "~~No BIOS changes detected~~"
                                Clear-ScriptVariable
                                Exit 0
                            }
                    }
            }
        else
            {
                # write eventlog
                Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType error -EventId 11 -Message "Script Error $($_.Exception.Message)" -ErrorAction SilentlyContinue

                Write-Output "|Script Error|"
                Write-Output "~~Script Error: $($_.Exception.Message)~~"
                Clear-ScriptVariable
                Exit 1
            }
    }
catch
    {
        # write eventlog
        Write-EventLog -LogName Dell -Source "BIOSDetection" -EntryType error -EventId 11 -Message "Script Error $($_.Exception.Message)" -ErrorAction SilentlyContinue

        Write-Output "|Script Error|"
        Write-Output "~~Script Error: $($_.Exception.Message)~~"
        Clear-ScriptVariable
        Exit 1
    }