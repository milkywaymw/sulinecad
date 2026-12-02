param(
  [Parameter(Mandatory=$true)][string]$Code,
  [int]$TimeoutMs = 60000
)

$port = 9876
$client = New-Object System.Net.Sockets.TcpClient('127.0.0.1', $port)
$stream = $client.GetStream()
$stream.ReadTimeout = $TimeoutMs
$stream.WriteTimeout = $TimeoutMs
$writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
$writer.AutoFlush = $true
$reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)

$payload = @{
  jsonrpc = '2.0'
  id = 1
  method = 'tools/call'
  params = @{
    name = 'eval_ruby'
    arguments = @{ code = $Code }
  }
} | ConvertTo-Json -Depth 12 -Compress

$writer.WriteLine($payload)
$line = $reader.ReadLine()
$client.Close()

if ($line) {
  try { $line | ConvertFrom-Json | ConvertTo-Json -Depth 20 } catch { $line }
} else {
  Write-Error 'No response from SketchUp MCP'
}
