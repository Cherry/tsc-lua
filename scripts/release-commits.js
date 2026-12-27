// Leaves commits that only touch the website or docs out of releases: neither is in the npm package, and the site deploys on its own.
import { execFileSync } from 'node:child_process';

import * as commitAnalyzer from '@semantic-release/commit-analyzer';
import * as notesGenerator from '@semantic-release/release-notes-generator';

const NOT_PACKAGED = ['site/', 'docs/', 'wrangler.jsonc'];

function touchesPackage(hash, cwd) {
	const files = execFileSync('git', ['diff-tree', '--no-commit-id', '--name-only', '-r', '--root', hash], { cwd, encoding: 'utf8' })
		.split('\n')
		.filter(Boolean);
	return files.some(file => !NOT_PACKAGED.some(prefix => file.startsWith(prefix)));
}

function onlyPackageCommits(context) {
	return { ...context, commits: context.commits.filter(commit => touchesPackage(commit.hash, context.cwd)) };
}

export function analyzeCommits(pluginConfig, context) {
	return commitAnalyzer.analyzeCommits(pluginConfig, onlyPackageCommits(context));
}

export function generateNotes(pluginConfig, context) {
	return notesGenerator.generateNotes(pluginConfig, onlyPackageCommits(context));
}
