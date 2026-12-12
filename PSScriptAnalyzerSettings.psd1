# PSScriptAnalyzer settings for CI (Invoke-ScriptAnalyzer -Settings ./PSScriptAnalyzerSettings.psd1).
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',                            # installer and tests talk to the console on purpose
        'PSUseSingularNouns',                               # Get-Credentials, Get-Posts read naturally
        'PSUseShouldProcessForStateChangingFunctions',      # internal helpers, not public cmdlets
        'PSAvoidUsingConvertToSecureStringWithPlainText'    # only the install test, with a dummy password
    )
}
