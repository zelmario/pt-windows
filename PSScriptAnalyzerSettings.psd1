# SPDX-License-Identifier: Apache-2.0
# PSScriptAnalyzer settings for pt-windows. These are command-line tools, not
# modules: Write-Host is the console output, helper names follow the Linux
# tools they replace, and parameters are often used inside functions, which
# PSReviewUnusedParameter does not see.
@{
    ExcludeRules = @(
        'PSAvoidUsingPositionalParameters',
        'PSAvoidUsingWriteHost',
        'PSUseApprovedVerbs',
        'PSUseSingularNouns',
        'PSReviewUnusedParameter',
        'PSUseShouldProcessForStateChangingFunctions'
    )
}
