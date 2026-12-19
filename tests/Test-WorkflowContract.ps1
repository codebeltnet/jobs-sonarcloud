$ErrorActionPreference = 'Stop'

$text = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '.github' 'workflows' 'default.yml') -Raw) -replace "`r", ''

function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { throw $Message } }

# Defaults and optional inputs.
$default = [regex]::Match($text, '(?m)^      parameters:\n(?:        .*\n)*?        default: >-\n(?<value>(?:          .*\n)+)').Groups['value'].Value
$default = (($default.Trim() -split '\n').Trim()) -join ' '
Assert ($default -ceq "-d:sonar.exclusions='**/obj/**,**/bin/**' -d:sonar.coverage.exclusions='.*/**/*'") "Unexpected parameters default: $default"
foreach ($name in 'branch', 'revision') {
  Assert ($text -match "(?m)^      ${name}:\n        description: .+\n        required: false\n        type: string\n        default: ''$") "The $name input must be an optional string that defaults to empty."
}

# Composition: each identity property is emitted only for a non-empty input, ahead of the caller's parameters.
$composition = @'
          parameters: >-
            ${{ inputs.branch != '' && format('-d:sonar.branch.name=''{0}''', inputs.branch) || '' }}
            ${{ inputs.revision != '' && format('-d:sonar.scm.revision=''{0}''', inputs.revision) || '' }}
            ${{ inputs.parameters }}
'@ -replace "`r", ''
Assert ($text.Contains($composition)) 'The scanner parameters must compose branch, revision and parameters.'

# The default coverage exclusion, translated with SonarQube's wildcard rules: anchored, literal dot, * stays in a segment, **/ spans zero or more.
$pattern = [regex]::Match($default, "sonar\.coverage\.exclusions='([^']+)'").Groups[1].Value
$regex = '^' + [regex]::Escape($pattern).Replace('\*\*/', '(?:.*/|)').Replace('\*', '[^/]*') + '$'
foreach ($path in '.docfx/Program.cs', '.docfx/app/Program.cs', '.github/scripts/build.js') { Assert ($path -cmatch $regex) "$path must be excluded from coverage." }
foreach ($path in 'src/App/Program.cs', 'src/.internal/Program.cs', 'src/App/.config/Program.cs', 'Program.cs') { Assert ($path -cnotmatch $regex) "$path must stay eligible for coverage." }

# Run the workflow's actual validation script.
$run = [regex]::Match($text, '(?m)^      - name: Validate analysis identity\n(?:        .*\n)*?        run: \|\n(?<run>(?:          .*\n)+)').Groups['run'].Value
Assert ($run.Length -gt 0) 'Missing workflow step: Validate analysis identity'
$script = Join-Path ([IO.Path]::GetTempPath()) "jobs-sonarcloud-$([guid]::NewGuid().ToString('N')).ps1"
$sha = '0123456789abcdef0123456789abcdef01234567'
$cases = @(
  @{ Name = 'release'; Branch = 'main'; Revision = $sha; Parameters = $default; Error = '' }
  @{ Name = 'prerelease'; Branch = 'v3.3.0/sonar-exclusions'; Revision = $sha; Parameters = $default; Error = '' }
  @{ Name = 'revision only'; Branch = ''; Revision = $sha; Parameters = '-d:sonar.branch.name=main'; Error = '' }
  @{ Name = 'branch only'; Branch = 'main'; Revision = ''; Parameters = "-d:sonar.scm.revision=$sha"; Error = '' }
  @{ Name = 'custom parameters'; Branch = 'main'; Revision = $sha; Parameters = '-d:sonar.verbose=true'; Error = '' }
  @{ Name = 'empty parameters'; Branch = 'main'; Revision = $sha; Parameters = ''; Error = '' }
  @{ Name = 'duplicate branch'; Branch = 'main'; Revision = ''; Parameters = '-d:sonar.branch.name=other'; Error = 'sonar.branch.name' }
  @{ Name = 'quoted duplicate branch'; Branch = 'main'; Revision = ''; Parameters = '/d:"sonar.branch.name"=other'; Error = 'sonar.branch.name' }
  @{ Name = 'pull request conflict'; Branch = 'main'; Revision = ''; Parameters = '-d:sonar.pullrequest.key=1'; Error = 'sonar.pullrequest.key' }
  @{ Name = 'duplicate revision'; Branch = ''; Revision = $sha; Parameters = '-d:sonar.scm.revision=other'; Error = 'sonar.scm.revision' }
  @{ Name = 'injected argument'; Branch = "main' -d:sonar.verbose='true"; Revision = ''; Parameters = ''; Error = 'The branch input cannot contain' }
  @{ Name = 'whitespace revision'; Branch = ''; Revision = "$sha`n"; Parameters = ''; Error = 'The revision input cannot contain' }
)
$names = 'INPUT_BRANCH', 'INPUT_REVISION', 'INPUT_PARAMETERS'
$previous = @{}
foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name) }
try {
  Set-Content -LiteralPath $script -Value ($run -replace '(?m)^          ', '')
  foreach ($case in $cases) {
    $env:INPUT_BRANCH = $case.Branch
    $env:INPUT_REVISION = $case.Revision
    $env:INPUT_PARAMETERS = $case.Parameters
    $output = (& pwsh -NoProfile -File $script 2>&1 | Out-String)
    if ($case.Error -eq '') {
      Assert ($LASTEXITCODE -eq 0) "Case '$($case.Name)' must pass: $output"
    } else {
      Assert ($LASTEXITCODE -eq 1 -and $output.Contains('::error::') -and $output.Contains($case.Error)) "Case '$($case.Name)' must fail with '$($case.Error)': $output"
    }
  }
} finally {
  foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
  Remove-Item -LiteralPath $script -ErrorAction SilentlyContinue
}

Write-Host "SonarCloud reusable workflow contract passed ($($cases.Count) validation cases)."
# The last validation case exits 1 by design; do not leak its exit code to the runner.
exit 0
