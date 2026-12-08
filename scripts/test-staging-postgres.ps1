param(
    [Parameter(Mandatory)] [string]$PostgresBin,
    [Parameter(Mandatory)] [string]$Java17,
    [string]$JdbcJar = (Join-Path $env:USERPROFILE '.m2/repository/org/postgresql/postgresql/42.7.7/postgresql-42.7.7.jar')
)
$ErrorActionPreference = 'Stop'
$postgresPath = (Resolve-Path -LiteralPath $PostgresBin).Path
$javaPath = Join-Path (Resolve-Path -LiteralPath $Java17).Path 'bin/java.exe'
$jdbcPath = (Resolve-Path -LiteralPath $JdbcJar).Path
$projectRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$targetPath = [IO.Path]::GetFullPath((Join-Path $projectRoot 'target'))
$workPath = [IO.Path]::GetFullPath((Join-Path $targetPath ('pg-local-' + [Guid]::NewGuid().ToString('N'))))
if ((Split-Path $workPath -Parent) -ne $targetPath) { throw 'Unexpected PostgreSQL test path' }

$cluster = Join-Path $workPath 'data'
$passwordFile = Join-Path $workPath 'password'
$previousPassword = $env:PGPASSWORD
$serverStarted = $false
New-Item -ItemType Directory -Path $workPath | Out-Null
try {
    $env:PGPASSWORD = [Guid]::NewGuid().ToString('N')
    Set-Content -LiteralPath $passwordFile -Value $env:PGPASSWORD -Encoding ascii
    & (Join-Path $postgresPath 'initdb.exe') -D $cluster -U postgres -A scram-sha-256 "--pwfile=$passwordFile" --locale=C --encoding=UTF8
    if ($LASTEXITCODE -ne 0) { throw 'initdb failed' }
    Remove-Item -LiteralPath $passwordFile

    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    & (Join-Path $postgresPath 'pg_ctl.exe') start -D $cluster -l (Join-Path $workPath 'postgres.log') -o "-h 127.0.0.1 -p $port" -w -t 30
    if ($LASTEXITCODE -ne 0) { throw 'Local PostgreSQL did not start' }
    $serverStarted = $true

    Push-Location -LiteralPath $projectRoot
    try {
        & $javaPath -cp $jdbcPath db/test/PromotionSqlTest.java "jdbc:postgresql://127.0.0.1:$port/promotion_test" --create
        if ($LASTEXITCODE -ne 0) { throw 'PostgreSQL integration tests failed' }
    } finally { Pop-Location }
} finally {
    $env:PGPASSWORD = $previousPassword
    if ($serverStarted) {
        & (Join-Path $postgresPath 'pg_ctl.exe') stop -D $cluster -m fast -w -t 20
        if ($LASTEXITCODE -ne 0) { throw "Could not stop the test server at $cluster" }
    }
    if ((Split-Path $workPath -Parent) -eq $targetPath -and (Split-Path $workPath -Leaf) -like 'pg-local-*') {
        Remove-Item -LiteralPath $workPath -Recurse -Force
    }
}
