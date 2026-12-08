<#
_author_ = Sven Riebe <sven_riebe@Dell.com>
_twitter_ = @SvenRiebe
_version_ = 1.2.0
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

<#Change Log

1.0.0   inital version
1.0.1   integrated function for selection values and rework String Cut by select last Word
1.1.0   Some kinds of detections shows UNAVAILABLE or WARNING this will be translate to PASS by function set-value.
        Switching Single Values to Array
        Checking if Trusted Device is installed first
1.2.0   Update functions Get-SafeBIOSValue and get-InstallStatus (will reponce faster now)
        Add new parameters SecuredComponentVerification and CVEVerification
        Updated error logig for script issues and software not installed

#>

<#
.Synopsis
   Intune Custom Compliance script to monitor Dell Trusted Device Agent security score and compliance status.

.DESCRIPTION
   This PowerShell script is designed for Microsoft Intune Custom Compliance to monitor the security posture
   of Dell devices using the Dell Trusted Device Agent. It reads security assessment data from the Windows
   Event Log and converts it to a JSON format suitable for Intune compliance reporting.

   The script performs the following:
   - Checks if Dell Trusted Device Agent is installed on the device
   - Queries the Dell Event Log (Source: "Trusted Device | Security Assessment") for the latest security assessment
   - Extracts the following security metrics:
     * Security Score (overall security rating)
     * Antivirus status
     * BIOS Admin Password protection
     * BIOS Verification status
     * ME (Management Engine) Verification
     * Disk Encryption status
     * Firewall solution status
     * Indicators of Attack (IAO)
     * TPM enabled status
     * Secured Component Verification
     * CVE (Common Vulnerabilities and Exposures) Verification
   - Converts WARNING and UNAVAILABLE status to PASS (only FAIL remains as failure)
   - Returns a JSON object with all compliance data for Intune processing

   Prerequisites:
   - Dell Trusted Device Agent must be installed on the target device
   - Download: https://www.dell.com/support/home/en-us/product-support/product/trusted-device/drivers
   - This script does not reboot the system

   Exit Behavior:
   - If Trusted Device Agent is installed: Returns actual security data from Event Log
   - If Trusted Device Agent is not installed: Returns default PASS values with Installed=false
   - If script encounters an error: Returns default PASS values with ScriptError=true

.EXAMPLE
   Normal operation - Trusted Device Agent installed:
   .\Intune_2_Compliance_Sensor_SafeBIOS.ps1
   Output: {"Installed":true,"ScriptError":false,"SecurityScore":"85","AntiVirus":"PASS","BIOSAdminPW":"PASS","BIOSVerfication":"PASS","DiskEncryption":"PASS","Firewall":"PASS","IndicatorOfAttack":"PASS","TPM":"PASS","vProVerification":"PASS","SecuredComponentVerification":"PASS","CVEVerification":"PASS"}

.EXAMPLE
   Trusted Device Agent not installed:
   .\Intune_2_Compliance_Sensor_SafeBIOS.ps1
   Output: {"Installed":false,"ScriptError":false,"SecurityScore":"100","AntiVirus":"Pass","BIOSAdminPW":"Pass","BIOSVerfication":"Pass","DiskEncryption":"Pass","Firewall":"Pass","IndicatorOfAttack":"Pass","TPM":"Pass","vProVerification":"Pass","SecuredComponentVerification":"Pass","CVEVerification":"Pass"}

.EXAMPLE
   Script error encountered:
   .\Intune_2_Compliance_Sensor_SafeBIOS.ps1
   Output: {"Installed":true,"ScriptError":true,"SecurityScore":"100","AntiVirus":"Pass","BIOSAdminPW":"Pass","BIOSVerfication":"Pass","DiskEncryption":"Pass","Firewall":"Pass","IndicatorOfAttack":"Pass","TPM":"Pass","vProVerification":"Pass","SecuredComponentVerification":"Pass","CVEVerification":"Pass"}

.EXAMPLE
   Intune Integration:
   Upload this script to Intune > Devices > Compliance scripts > Add
   Create a JSON file to map the output properties to compliance rules
   Properties available: SecurityScore, AntiVirus, BIOSAdminPW, BIOSVerfication, DiskEncryption, Firewall, IndicatorOfAttack, TPM, vProVerification, SecuredComponentVerification, CVEVerification
#>

###########################################
####        Set StrictMODE             ####
###########################################
Set-StrictMode -Version Latest

###########################################
####        Variable section           ####
###########################################
$SafeBIOS = @()
$hash = @{}
$AppName = "Dell*Trusted*Device"

###########################################
####        Function section           ####
###########################################

# Function for snipping SafeBIOS values from the MS Event
function Get-SafeBIOSValue
    {
        # Parameter
        param(
                [string]$Value
                )

        # Collect last MS Event for Trusted Device | Security Assessment
        $SelectLastLog = Get-EventLog -LogName Dell -Source "Trusted Device | Security Assessment" -Newest 1 | Select-Object -ExpandProperty message

        # Prepare value for single line and value
        $SearchString = "*" + $Value + "*"
        $ScoreData = $SelectLastLog -split '\r?\n'
        $ScoreValue = $ScoreData | Where-Object { $_ -like $SearchString }
        $ScoreLine = ($ScoreValue).Split(': ')[-1]

        $ScoreValue = $ScoreLine

        Return $ScoreValue
    }

# Function for converting Value to FAIL or PASS
function Convert-ComplianceValue
    {
        param
            (
                [Parameter(mandatory=$true)][string]$valueSafeBIOS
            )

        switch ($valueSafeBIOS)
            {
                FAIL {"FAIL"}
                Default {"PASS"}
            }
    }

# Function check Dell Trusted Device is installed
function get-InstallStatus
    {
        param(
                    [Parameter(mandatory=$false)][string]$NamePattern
            )

        $CheckInstall = $null

        # Uninstall-Path (64-bit & 32-bit)
        $paths = @(
                    "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
                    "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
                )
            $CheckInstall = foreach ($path in $paths)
                        {
                            Get-ItemProperty -Path $paths[0] -ErrorAction SilentlyContinue | Where-Object {$_.PSObject.Properties.Name -contains 'DisplayName' -and $_.DisplayName -like $NamePattern}
                        }

        If ($null -ne $CheckInstall)
            {
                Return $true
            }
        else
            {
                Return $false
            }
    }

###########################################
####        Program section            ####
###########################################

try
    {
        If ((get-InstallStatus -NamePattern $AppName) -eq $true)
            {

                #Select score values
                $SafeBIOS = @(
                                    [PSCustomObject]@{Name = "Score"; Value = Get-SafeBIOSValue -Value 'Score'}
                                    [PSCustomObject]@{Name = "Antivirus"; Value = Get-SafeBIOSValue -Value 'Antivirus'}
                                    [PSCustomObject]@{Name = "BIOSPWD"; Value = Get-SafeBIOSValue -Value 'BIOS Admin'}
                                    [PSCustomObject]@{Name = "BIOSVerification"; Value = Get-SafeBIOSValue -Value 'BIOS Verification'}
                                    [PSCustomObject]@{Name = "MEVerification"; Value = Get-SafeBIOSValue -Value 'ME Verification'}
                                    [PSCustomObject]@{Name = "DiskEncryption"; Value = Get-SafeBIOSValue -Value 'Disk Encryption'}
                                    [PSCustomObject]@{Name = "Firewall"; Value = Get-SafeBIOSValue -Value 'Firewall solution'}
                                    [PSCustomObject]@{Name = "IAO"; Value = Get-SafeBIOSValue -Value 'Indicators of Attack'}
                                    [PSCustomObject]@{Name = "TPM"; Value = Get-SafeBIOSValue -Value 'TPM enabled'}
                                    [PSCustomObject]@{Name = "SecuredComponentVerification"; Value = Get-SafeBIOSValue -Value 'Secured Component'}
                                    [PSCustomObject]@{Name = "CVEVerification"; Value = Get-SafeBIOSValue -Value 'CVE'}
                                )

                # Replacing informations like WARINING, UNAVAILABLE, default Value = PASS
                foreach ($SafeResult in $SafeBIOS)
                    {
                        if($SafeResult.Name -ne "Score")
                            {
                                $SafeResult.Value = Convert-ComplianceValue -valueSafeBIOS $SafeResult.Value
                            }
                    }

                #prepare variable for Intune
                $hash = @{
                            Installed = $true;
                            ScriptError = $false;
                            SecurityScore = ($SafeBIOS | Where-Object Name -eq "Score" | Select-Object -ExpandProperty Value);
                            AntiVirus = ($SafeBIOS | Where-Object Name -eq "Antivirus" | Select-Object -ExpandProperty Value);
                            BIOSAdminPW = ($SafeBIOS | Where-Object Name -eq "BIOSPWD" | Select-Object -ExpandProperty Value);
                            BIOSVerfication = ($SafeBIOS | Where-Object Name -eq "BIOSVerification" | Select-Object -ExpandProperty Value);
                            DiskEncryption = ($SafeBIOS | Where-Object Name -eq "DiskEncryption" | Select-Object -ExpandProperty Value);
                            Firewall = ($SafeBIOS | Where-Object Name -eq "Firewall" | Select-Object -ExpandProperty Value);
                            IndicatorOfAttack = ($SafeBIOS | Where-Object Name -eq "IAO" | Select-Object -ExpandProperty Value);
                            TPM = ($SafeBIOS | Where-Object Name -eq "TPM" | Select-Object -ExpandProperty Value);
                            vProVerification = ($SafeBIOS | Where-Object Name -eq "MEVerification" | Select-Object -ExpandProperty Value);
                            SecuredComponentVerification = ($SafeBIOS | Where-Object Name -eq "SecuredComponentVerification" | Select-Object -ExpandProperty Value);
                            CVEVerification = ($SafeBIOS | Where-Object Name -eq "CVEVerification" | Select-Object -ExpandProperty Value)
                        }

                #convert variable to JSON format
                return $hash | ConvertTo-Json -Compress
            }
        else
            {
                #prepare variable for Intune
                $hash = @{
                            Installed = $false;
                            ScriptError = $false;
                            SecurityScore = "100";
                            AntiVirus = "Pass";
                            BIOSAdminPW = "Pass";
                            BIOSVerfication = "Pass";
                            DiskEncryption = "Pass";
                            Firewall = "Pass";
                            IndicatorOfAttack = "Pass";
                            TPM = "Pass";
                            vProVerification = "Pass";
                            SecuredComponentVerification = "Pass";
                            CVEVerification = "Pass";
                        }

                #convert variable to JSON format
                return $hash | ConvertTo-Json -Compress
            }
    }
catch
    {
        #prepare variable for Intune
        $hash = @{
                    Installed = $true;
                    ScriptError = $true;
                    SecurityScore = "100";
                    AntiVirus = "Pass";
                    BIOSAdminPW = "Pass";
                    BIOSVerfication = "Pass";
                    DiskEncryption = "Pass";
                    Firewall = "Pass";
                    IndicatorOfAttack = "Pass";
                    TPM = "Pass";
                    vProVerification = "Pass";
                    SecuredComponentVerification = "Pass";
                    CVEVerification = "Pass";
                }

        #convert variable to JSON format
        return $hash | ConvertTo-Json -Compress
    }