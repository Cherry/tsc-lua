-- Shares work with copies of the process: parsing (see ts/parsecopies.lua) and type checking
-- (see ts/checkcopies.lua), whose functions gather the diagnostics a copy finds.
-- overrides: Program__collectCheckerDiagnosticsFromFiles checkerPool__GetGlobalDiagnostics Program__getDeclarationDiagnosticsForFile
-- overrides: Program__SymbolCount Program__TypeCount Program__InstantiationCount
-- overrides: compilerHost__GetSourceFile filesParser__parse checkerPool__createCheckers GetDiagnosticsOfAnyProgram
return function(P)
	require('ts.parsecopies').install(P)
	require('ts.checkcopies').install(P)
end
