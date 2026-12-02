@{
	ExcludeRules = @(
		'PSAvoidUsingWriteHost'
		'PSAvoidUsingPositionalParameters'
		'PSUseShouldProcessForStateChangingFunctions'
		'PSUseSingularNouns'
		'PSUseApprovedVerbs'
	)
	Rules        = @{
		PSUseCompatibleSyntax = @{
			Enable         = $true
			TargetVersions = @('5.1', '7.0')
		}
	}
}
