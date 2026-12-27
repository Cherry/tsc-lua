import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
	afterAll,
	beforeAll,
	describe,
	expect,
	it,
} from 'vitest';

// @ts-expect-error -- a plain JavaScript module that semantic-release loads
import { analyzeCommits } from '../scripts/release-commits.js';

const logger = { log() {} };
let dir: string;

function git(...args: string[]): string {
	// A throwaway repository, so its commits aren't signed with the user's key.
	return execFileSync('git', ['-c', 'commit.gpgsign=false', '-c', 'user.name=test', '-c', 'user.email=test@example.com', ...args], { cwd: dir, encoding: 'utf8' }).trim();
}

function commit(message: string, ...files: string[]): { hash: string; message: string; } {
	for (const file of files) {
		fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
		fs.writeFileSync(path.join(dir, file), message);
	}
	git('add', '-A');
	git('commit', '-q', '-m', message);
	return { hash: git('rev-parse', 'HEAD'), message };
}

describe('release commits', () => {
	beforeAll(() => {
		dir = fs.mkdtempSync(path.join(os.tmpdir(), 'tsc-lua-release-'));
		git('init', '-q');
	});

	afterAll(() => {
		fs.rmSync(dir, { recursive: true, force: true });
	});

	it('does not release for commits only to the site or docs', async () => {
		const site = commit('feat: a new page', 'site/index.html', 'docs/RUNTIME.md', 'wrangler.jsonc');

		expect(await analyzeCommits({}, { commits: [site], cwd: dir, logger })).toBeNull();
	});

	it('releases for the package commits alone when both kinds are present', async () => {
		const site = commit('feat: another page', 'site/index.html');
		const fix = commit('fix: a bug', 'runtime/rt.lua', 'site/index.html');

		expect(await analyzeCommits({}, { commits: [site, fix], cwd: dir, logger })).toBe('patch');
	});
});
