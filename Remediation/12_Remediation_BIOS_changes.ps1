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
   Script to revert unauthorized BIOS changes on Dell devices.
.DESCRIPTION
   This PowerShell script is designed to automatically revert BIOS changes
   that were detected by the companion detection script (12_Detection_BIOS_changes.ps1).

   The script reads the BIOSChanges JSON file created by the detection script and uses the Dell
   CIM Interface to restore BIOS settings to their expected values. It handles both:
   - Compliance violations: Settings that don't match the defined compliance requirements
   - Baseline changes: Settings that have been modified from the established baseline

   The script supports devices with and without BIOS Admin Password and will attempt to remediate
   all detected changes. Results are logged to the Windows Event Log (Source: BIOSRemediation, Log: Dell).

   Exit Codes:
   - 0: Remediation successful or no changes needed
   - 1: Remediation failed or script error

   Usage: Deployed as Intune Remediation script (paired with detection script)

.EXAMPLE
   No changes needed:
   .\12_Remediation_BIOS_changes.ps1
   Output: |no changes needed| ~~Found no BIOSChange JSON file no changes executed~~
   Action: Returns exit code 0, no remediation performed

.EXAMPLE
   Successful remediation:
   .\12_Remediation_BIOS_changes.ps1
   Output: |Remediation successful| ~~All BIOS changes remediated successfully: ...~~
   Action: Restores BIOS settings to baseline/compliance values, returns exit code 0

.EXAMPLE
   Partial remediation failure:
   .\12_Remediation_BIOS_changes.ps1
   Output: |Remediation failed| ~~Some BIOS changes could not be remediated: ...~~
   Action: Some settings could not be restored, returns exit code 1

.EXAMPLE
   Script error:
   .\12_Remediation_BIOS_changes.ps1
   Output: |Script Error| ~~Script Error ...~~
   Action: Script encountered an error, returns exit code 1
#>

#########################################################################################################
####                                    StrictMode Section                                           ####
#########################################################################################################
Set-StrictMode -Version Latest

#########################################################################################################
####                                    Variable Section                                             ####
#########################################################################################################

# Protected baseline directory for the oldest profile
$BIOSBaselineDir = "$env:SystemDrive\Dell\BIOS\Baseline"

# BIOS Classes for compatibility check
$BIOSClasses = @(
                    "EnumerationAttribute",
                    "StringAttribute",
                    "IntegerAttribute",
                    "CollectionAttribute"
                )
$Pattern = $null
$Files = $null
$LatestFile = $null
$BIOSChanges = $null
$RemediatedSettings = $null
$AllSuccess = $true
$ClassChanges = $null
$AttributeName = $null
$TargetValue = $null
$Result = $null
$RemediationMessage = $null
$SettingsString = $null

#########################################################################################################
####                                    Cleanup Variables Function                                   ####
#########################################################################################################
function Clear-ScriptVariable
    {
        <#
        .SYNOPSIS
        Cleans up global script variables to prevent reuse of values from previous script runs.
        .DESCRIPTION
        Removes all global script variables defined at the beginning of the script.
        #>
        Remove-Variable -Name BIOSBaselineDir -ErrorAction SilentlyContinue -Scope Script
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

function set-BIOSSetting
    {
        [CmdletBinding(SupportsShouldProcess = $true)]

        <#
        .Synopsis
        This function changing the Dell Client BIOS Settings by CIM

        .Description
        This function allows you agentless to set BIOS Pasword or to change BIOS Settings

        .Parameter SettingName
        Value is the name of the BIOS setting

        .Parameter SettingValue
        This is the value is the BIOS setting value, e.g. enabled or disabled or if you set/Change the new Password

        .Parameter BIOSPW
        This is the value is the existing BIOS Password set on the device. It will only needed if a BIOS Password is set on the device.


        Changelog:
            1.0.0 Initial Version
            1.0.1 add return for setting returncode to the mainscript
            1.0.2 switch from write-host to Write-Information, write-verbose and write-error
            1.0.3 add compatibility check, variable cleanup, StrictMode and Varible definition on top


        .Example
        This example will set the Chassis Intrusion detection to SilentEnable, if the Device has no BIOS Admin Password.

        set-BIOSSetting -SettingName ChasIntrusion -SettingValue SilentEnable

        .Example
        This example will set the Chassis Intrusion detection to SilentEnable, if the Device has BIOS Admin Password.

        set-BIOSSetting -SettingName ChasIntrusion -SettingValue SilentEnable -BIOSPW <Your BIOS Admin PWD>

        .Example
        This example will set a new BIOS Admin Password for the first time

        set-BIOSSetting -SettingName Admin -SettingValue <Your BIOS Admin PWD>

        .Example
        This example will change BIOS Admin Password

        set-BIOSSetting -SettingName Admin -SettingValue <Your NEW BIOS Admin PWD> -BIOSPW <Your OLD BIOS Admin PWD>

        .Example
        This example will Clear BIOS Admin Password

        set-BIOSSetting -SettingName Admin -SettingValue ClearPWD -BIOSPW <Your OLD BIOS Admin PWD>

        #>

        param
            (

                [Parameter(mandatory=$true)] [String]$SettingName,
                [Parameter(mandatory=$true)] [String]$SettingValue,
                [Parameter(mandatory=$false)] [String]$BIOSPW

            )

        #########################################################################################################
        ####                                    Variable Section                                            ####
        #########################################################################################################
        $BIOSInterface = $null
        $SecurityInterface = $null
        $BIOSAdminPW = $null
        $encoder = $null
        $AdminBytes = $null
        $argumentsWithPWD = $null
        $argumentsNoPWD = $null
        $SetResult = $null
        $result = $null
        $errMsg = $null

        #########################################################################################################
        ####                                    Program Section                                              ####
        #########################################################################################################

        # connect BIOS Interface
        try
            {
                # get BIOS WMI Interface
                $BIOSInterface = Get-CimInstance -Namespace root\dcim\sysman\biosattributes -Class BIOSAttributeInterface -ErrorAction Stop
                $SecurityInterface = Get-CimInstance -Namespace root\dcim\sysman\wmisecurity -Class SecurityInterface -ErrorAction Stop
                Write-Information "BIOS Interface connected" -InformationAction Continue
            }
        catch
            {
                Write-Error "Error : BIOS interface access denied or unreachable"
                Write-Information "Status : false" -InformationAction Continue
                Return $false
            }


        # Check if BIOS Setting need BIOS Admin PWD
        try
            {
                # Check BIOS AttributName AdminPW is set
                $BIOSAdminPW = Get-CimInstance -Namespace root/dcim/sysman/wmisecurity -ClassName PasswordObject -Filter "NameId='Admin'" | Select-Object -ExpandProperty IsPasswordSet

                if ($BIOSAdminPW -match "1")
                    {
                        Write-Information "BIOS Admin PW is set on this Device" -InformationAction Continue

                        If ($null -eq $BIOSPW)
                            {
                                Write-Information "Message : required parameter BIOSPW is empty" -InformationAction Continue
                                Return $false
                            }

                        #Get encoder for encoding password
                        $encoder = New-Object System.Text.UTF8Encoding

                        #encode the password
                        $AdminBytes = $encoder.GetBytes($BIOSPW)

                        If (($SettingName -ne "Admin") -and ($SettingName -ne "System"))
                            {
                                ######################################
                                ####  BIOS Setting with Admin PWD ####
                                ######################################

                                try
                                    {
                                        # Argument
                                        $argumentsWithPWD = @{
                                                                AttributeName=$SettingName;
                                                                AttributeValue=$SettingValue;
                                                                SecType=1;
                                                                SecHndCount=$AdminBytes.Length;
                                                                SecHandle=$AdminBytes;
                                                            }

                                        # Set a BIOS Attribute
                                        Write-Information "Set Bios" -InformationAction Continue
                                        $SetResult = Invoke-CimMethod -InputObject $BIOSInterface -MethodName SetAttribute -Arguments $argumentsWithPWD -ErrorAction Stop

                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                switch ( $SetResult.Status )
                                                    {
                                                        0 { $result = 'Success' }
                                                        1 { $result = 'Failed' }
                                                        2 { $result = 'Invalid Parameter' }
                                                        3 { $result = 'Access Denied'  }
                                                        4 { $result = 'Not Supported' }
                                                        5 { $result = 'Memory Error'  }
                                                        6 { $result = 'Protocol Error' }
                                                        default { $result ='Unknown' }
                                                    }
                                                Write-Information "Message : BIOS setting $result" -InformationAction Continue
                                                return $SetResult.Status
                                            }
                                    }
                                catch
                                    {
                                        $errMsg = $_.Exception.Message
                                        Write-Information $errMsg -InformationAction Continue
                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                        switch ($SetResult.Status)
                                                            {
                                                                0 { $result = 'Success' }
                                                                1 { $result = 'Failed' }
                                                                2 { $result = 'Invalid Parameter' }
                                                                3 { $result = 'Access Denied'  }
                                                                4 { $result = 'Not Supported' }
                                                                5 { $result = 'Memory Error'  }
                                                                6 { $result = 'Protocol Error' }
                                                                default { $result ='Unknown' }
                                                            }
                                                        Write-Information "Message : BIOS Password setting $result" -InformationAction Continue
                                                        return $SetResult.Status
                                            }
                                    }
                            }
                        else
                            {
                                ################################################
                                ####  BIOS Change/Delete Admin or Sytem PWD ####
                                ################################################
                                try
                                    {
                                        If($SettingValue -eq "ClearPWD")
                                            {
                                                Write-Information "Admin PWD clear" -InformationAction Continue
                                                # Argument
                                                $argumentsWithPWD = @{
                                                                        NameId=$SettingName;
                                                                        NewPassword="";
                                                                        OldPassword=$BIOSPW;
                                                                        SecType=1;
                                                                        SecHndCount=$AdminBytes.Length;
                                                                        SecHandle=$AdminBytes;
                                                                    }
                                            }
                                        else
                                            {
                                                Write-Information "Admin PWD change" -InformationAction Continue
                                                # Argument
                                                $argumentsWithPWD = @{
                                                                        NameId=$SettingName;
                                                                        NewPassword=$SettingValue;
                                                                        OldPassword=$BIOSPW;
                                                                        SecType=1;
                                                                        SecHndCount=$AdminBytes.Length;
                                                                        SecHandle=$AdminBytes;
                                                                    }
                                            }


                                        # Set a BIOS Attribute
                                        $SetResult = Invoke-CimMethod -InputObject $SecurityInterface -MethodName SetnewPassword -Arguments $argumentsWithPWD #-ErrorAction Stop

                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS Password setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                switch ( $SetResult.Status )
                                                    {
                                                        0 { $result = 'Success' }
                                                        1 { $result = 'Failed' }
                                                        2 { $result = 'Invalid Parameter' }
                                                        3 { $result = 'Access Denied'  }
                                                        4 { $result = 'Not Supported' }
                                                        5 { $result = 'Memory Error'  }
                                                        6 { $result = 'Protocol Error' }
                                                        default { $result ='Unknown' }
                                                    }
                                                Write-Information "Message : BIOS Password setting $result" -InformationAction Continue
                                                return $SetResult.Status
                                            }
                                    }
                                catch
                                    {
                                        $errMsg = $_.Exception.Message
                                        Write-Information $errMsg -InformationAction Continue
                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS Password setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                switch ( $SetResult.Status )
                                                    {
                                                        0 { $result = 'Success' }
                                                        1 { $result = 'Failed' }
                                                        2 { $result = 'Invalid Parameter' }
                                                        3 { $result = 'Access Denied'  }
                                                        4 { $result = 'Not Supported' }
                                                        5 { $result = 'Memory Error'  }
                                                        6 { $result = 'Protocol Error' }
                                                        default { $result ='Unknown' }
                                                    }
                                                Write-Information "Message : BIOS Password setting $result" -InformationAction Continue
                                                return $SetResult.Status
                                            }
                                    }
                            }
                    }
                Else
                    {
                        Write-Information "No BIOS Admin PW is set on this Device" -InformationAction Continue

                        If (($SettingName -ne "Admin") -and ($SettingName -ne "System"))
                            {
                                #########################################
                                ####  BIOS Setting without Admin PWD ####
                                #########################################
                                try
                                    {
                                        # Argument
                                        $argumentsNoPWD = @{
                                                                AttributeName=$SettingName;
                                                                AttributeValue=$SettingValue;
                                                                SecType=0;
                                                                SecHndCount=0;
                                                                SecHandle=@()
                                                            }

                                        Write-Information "Set Bios Settings" -InformationAction Continue
                                        # Set a BIOS Attribute ChasIntrusion to EnabledSilent (BIOS password is not set)
                                        $SetResult = Invoke-CimMethod -InputObject $BIOSInterface -MethodName SetAttribute -Arguments $argumentsNoPWD -ErrorAction Stop

                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                switch ( $SetResult.Status )
                                                    {
                                                        0 { $result = 'Success' }
                                                        1 { $result = 'Failed' }
                                                        2 { $result = 'Invalid Parameter' }
                                                        3 { $result = 'Access Denied'  }
                                                        4 { $result = 'Not Supported' }
                                                        5 { $result = 'Memory Error'  }
                                                        6 { $result = 'Protocol Error' }
                                                        default { $result ='Unknown' }
                                                    }
                                                Write-Information "Message : BIOS setting $result" -InformationAction Continue
                                                return $SetResult.Status
                                            }
                                    }
                                catch
                                    {
                                        $errMsg = $_.Exception.Message
                                        Write-Information $errMsg -InformationAction Continue
                                        Write-Information "Message : BIOS setting failed" -InformationAction Continue
                                        return $SetResult.Status
                                    }


                            }
                        else
                            {
                                ######################################
                                ####  BIOS Set Admin or Sytem PWD ####
                                ######################################
                                try
                                    {

                                        # Argument
                                        $argumentsNoPWD = @{
                                                                NameId=$SettingName;
                                                                NewPassword=$SettingValue;
                                                                OldPassword="";
                                                                SecType=0;
                                                                SecHndCount=0;
                                                                SecHandle=@();
                                                            }

                                        Write-Information "Set Password" -InformationAction Continue

                                        # Set a BIOS Passwords
                                        $SetResult = Invoke-CimMethod -InputObject $SecurityInterface -MethodName SetnewPassword -Arguments $argumentsNoPWD -ErrorAction Stop

                                        If ($SetResult.Status -eq 0)
                                            {
                                                Write-Information "Message : BIOS Password setting success" -InformationAction Continue
                                                return $true
                                            }
                                        else
                                            {
                                                switch ( $SetResult.Status )
                                                    {
                                                        0 { $result = 'Success' }
                                                        1 { $result = 'Failed' }
                                                        2 { $result = 'Invalid Parameter' }
                                                        3 { $result = 'Access Denied'  }
                                                        4 { $result = 'Not Supported' }
                                                        5 { $result = 'Memory Error'  }
                                                        6 { $result = 'Protocol Error' }
                                                        default { $result ='Unknown' }
                                                    }
                                                Write-Information "Message : BIOS setting $result" -InformationAction Continue
                                                return $SetResult.Status
                                            }
                                    }
                                catch
                                    {
                                        $errMsg = $_.Exception.Message
                                        Write-Information $errMsg -InformationAction Continue
                                        Write-Information "Message : BIOS setting failed" -InformationAction Continue
                                        return $SetResult.Status
                                    }
                            }
                    }
            }
        catch
            {
                $errMsg = $_.Exception.Message
                Write-Information $errMsg -InformationAction Continue
                If ($SetResult.Status -eq 0)
                    {
                        Write-Information "Message : BIOS setting success" -InformationAction Continue
                        return $true
                    }
                else
                    {
                        switch ( $SetResult.Status )
                            {
                                0 { $result = 'Success' }
                                1 { $result = 'Failed' }
                                2 { $result = 'Invalid Parameter' }
                                3 { $result = 'Access Denied'  }
                                4 { $result = 'Not Supported' }
                                5 { $result = 'Memory Error'  }
                                6 { $result = 'Protocol Error' }
                                default { $result ='Unknown' }
                            }
                        Write-Information "Message : BIOS Password setting $result" -InformationAction Continue
                        return $SetResult.Status
                    }
                Write-Information "Status : False" -InformationAction Continue
                Return $false
            }
    }

#########################################################################################################
####                                    Program Section                                              ####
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
                [System.Diagnostics.EventLog]::CreateEventSource("BIOSRemediation", "Dell")
                Write-Verbose "Event source BIOSRemediation created for log Dell." -Verbose
            }
        catch
            {
                Write-Verbose "Event source BIOSRemediation exist." -Verbose
            }

        # Compatibility Check
        $isCompatible = Test-DellBIOSCompatibility

        if ($isCompatible -eq $false)
            {
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Warning -EventId 13 -Message "Dell BIOS CIM Interface not available - device not supported" -ErrorAction SilentlyContinue

                Write-Output "|Not compatible|"
                Write-Output "~~Dell BIOS CIM Interface not available - device not supported~~"
                Clear-ScriptVariable
                Exit 0
            }

        # Check if baseline directory exists
        if ((Test-Path -Path $BIOSBaselineDir) -eq $false)
            {
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Information -EventId 10 -Message "Found no BIOSChange JSON file no changes executed" -ErrorAction SilentlyContinue

                Write-Output "|no changes needed|"
                Write-Output "~~Found no BIOSChange JSON file no changes executed~~"
                Clear-ScriptVariable
                Exit 0
            }

        # Read the most recent BIOS changes file from baseline directory
        $Pattern = "BIOSChanges*.json"
        $Files = @(Get-ChildItem -Path $BIOSBaselineDir -Filter $Pattern -ErrorAction Stop)

        if ($Files.Count -eq 0)
            {
                # Write event log
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Information -EventId 10 -Message "Found no BIOSChange JSON file no changes executed" -ErrorAction SilentlyContinue

                Write-Output "|no changes needed|"
                Write-Output "~~Found no BIOSChange JSON file no changes executed~~"
                Clear-ScriptVariable
                Exit 0
            }

        $LatestFile = $Files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $BIOSChanges = Get-Content -Path $LatestFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json

        # Remediate each changed setting
        $RemediatedSettings = @()
        $AllSuccess = $true

        foreach ($Class in $BIOSChanges.PSObject.Properties)
            {
                $ClassChanges = $Class.Value

                foreach ($Change in $ClassChanges)
                    {
                        $AttributeName = $Change.AttributeName
                        $TargetValue = $Change.ExpectedValue

                # Special handling for Asset attribute - if value is empty or whitespace
                if ($AttributeName -eq "Asset" -and [string]::IsNullOrWhiteSpace($TargetValue))
                    {
                        $TargetValue = " "
                    }

                $Result = set-BIOSSetting -SettingName $AttributeName -SettingValue $TargetValue

                        if (($Result -is [bool] -and $Result) -or ($Result -is [int]  -and $Result -eq 0))
                            {
                                $RemediatedSettings += [PSCustomObject]@{
                                                                            AttributeName = $AttributeName
                                                                            TargetValue = $TargetValue
                                                                            Status = "Success"
                                                                        }
                            }
                        else
                            {
                                $RemediatedSettings += [PSCustomObject]@{
                                                                            AttributeName = $AttributeName
                                                                            TargetValue = $TargetValue
                                                                            Status = "Failed"
                                                                        }
                                $AllSuccess = $false
                            }
                    }
            }

        # Write event log
        $RemediationMessage = $RemediatedSettings | ConvertTo-Json

        if ($AllSuccess)
            {
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType Information -EventId 10 -Message "BIOS remediation successful: $RemediationMessage" -ErrorAction SilentlyContinue
            }
        else
            {
                Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType warning -EventId 13 -Message "BIOS remediation partially failed: $RemediationMessage" -ErrorAction SilentlyContinue
            }


        $SettingsString = ($RemediatedSettings | ForEach-Object {"$($_.AttributeName)=$($_.TargetValue) Result=$($_.Status)"}) -join ', '

        if ($AllSuccess)
            {
                    Write-Output "|Remediation successful|"
                    Write-Output "~~All BIOS changes remediated successfully: $SettingsString~~"
                    Clear-ScriptVariable
                    Exit 0
            }
        else
            {
                Write-Output "|Remediation failed|"
                Write-Output "~~Some BIOS changes could not be remediated: $SettingsString~~"
                Clear-ScriptVariable
                Exit 1
            }
    }
catch
    {
        # write eventlog
        Write-EventLog -LogName Dell -Source "BIOSRemediation" -EntryType error -EventId 11 -Message "Script Error $($_.Exception.Message)" -ErrorAction SilentlyContinue

        Write-Output "|Script Error|"
        Write-Output "~~Script Error $($_.Exception.Message)~~"
        Clear-ScriptVariable
        Exit 1
    }
