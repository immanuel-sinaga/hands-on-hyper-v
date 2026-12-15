#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membuat dua virtual switch Internal di laptop (L0): vSW-SiteA dan vSW-SiteB.
.NOTES
    Jalankan di: laptop (host Hyper-V L0), PowerShell sebagai Administrator.
    Tanpa VLAN. Laptop sendiri tidak diberi IP di subnet lab; routing antar situs dilakukan RTR-01.
#>

$switches = 'vSW-SiteA', 'vSW-SiteB'

foreach ($name in $switches) {
    if (Get-VMSwitch -Name $name -ErrorAction SilentlyContinue) {
        Write-Host "Switch $name sudah ada, dilewati." -ForegroundColor Yellow
        continue
    }
    New-VMSwitch -Name $name -SwitchType Internal | Out-Null
    Write-Host "Switch $name dibuat." -ForegroundColor Green
}

$switches | ForEach-Object { Get-VMSwitch -Name $_ } | Format-Table Name, SwitchType   # -Name hanya menerima satu nama
