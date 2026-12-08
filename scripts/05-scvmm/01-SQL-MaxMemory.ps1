#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Membatasi "max server memory" SQL Server di SCVMM-01 agar SQL tidak memakan RAM layanan SCVMM.

.EXAMPLE
    .\01-SQL-MaxMemory.ps1              # laptop 32 GB -> 2048 MB
    .\01-SQL-MaxMemory.ps1 -MaxMB 4096  # laptop 64 GB

.NOTES
    Jalankan di: SCVMM-01, setelah SQL Server 2022 terinstal (instance default MSSQLSERVER).
    Butuh sqlcmd (terpasang bersama SQL Server / SQL Server Command Line Utilities).
#>
param(
    [ValidateSet(2048, 4096)] [int]$MaxMB = 2048,
    [string]$Instance = 'localhost'
)

$query = @"
EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
EXEC sp_configure 'max server memory (MB)', $MaxMB; RECONFIGURE;
EXEC sp_configure 'max server memory (MB)';
"@

sqlcmd -S $Instance -E -Q $query
