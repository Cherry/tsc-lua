-- Parsing and type checking can be shared with copies of the process (see ts/checkcopies.lua),
-- which has to be decided before the program and its checkers are made. An incremental
-- compilation only shares the parsing.
-- overrides: performCompilation performIncrementalCompilation
return function(P)
	local copies = require('ts.checkcopies')
	local performCompilation = P.performCompilation
	P.performCompilation = function(ctx, sys, config, reportDiagnostic, reportErrorSummary, extendedConfigCache, compileTimes, testing)
		copies.begin(config, testing)
		local result =
			performCompilation(ctx, sys, config, reportDiagnostic, reportErrorSummary, extendedConfigCache, compileTimes, testing)
		copies.finish()
		return result
	end
	local performIncrementalCompilation = P.performIncrementalCompilation
	P.performIncrementalCompilation = function(
		ctx,
		sys,
		config,
		reportDiagnostic,
		reportErrorSummary,
		extendedConfigCache,
		compileTimes,
		testing
	)
		copies.begin(config, testing, true)
		return performIncrementalCompilation(
			ctx,
			sys,
			config,
			reportDiagnostic,
			reportErrorSummary,
			extendedConfigCache,
			compileTimes,
			testing
		)
	end
end
