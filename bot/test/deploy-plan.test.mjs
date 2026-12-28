// Which merged files make Deploy Bot (.github/workflows/deploy-bot.yml) roll out production: the workflow's own list, run
// by git on a throwaway repo. Too narrow a list would leave a real fix unshipped without a word.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const workflow = readFileSync(new URL('../../.github/workflows/deploy-bot.yml', import.meta.url), 'utf8');
const SHIPPED = ['bot/container/Dockerfile', 'bot/container/driver.mjs', 'bot/container/package.json', 'bot/package-lock.json',
  'bot/package.json', 'bot/public/board/board.js', 'bot/scripts/deploy.sh', 'bot/src/index.js', 'bot/wrangler.jsonc'];
const NOT_SHIPPED = ['bot/.gitignore', 'bot/BLOCKS.md', 'bot/README.md', 'bot/container/driver.test.mjs', 'bot/container/notes.md',
  'bot/test/worker.test.mjs', 'mini/meeting_bot.py'];

test('every shipped bot file deploys; docs, tests and other folders alone do not', (t) => {
  const list = workflow.match(/^ *shipped=\(.*\)$/m)?.[0];
  const diffs = workflow.match(/changed=\$\(git diff(?:-tree)? .*\)/g);
  assert.equal(diffs?.length, 2, 'one for a known live commit, one for an unknown one');
  const repo = mkdtempSync(join(tmpdir(), 'deploy-plan-'));
  t.after(() => rmSync(repo, { recursive: true, force: true }));
  const env = { PATH: process.env.PATH, HOME: repo, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null',
    GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.com', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.com' };
  const git = (...args) => execFileSync('git', args, { cwd: repo, env, encoding: 'utf8' }).trim();
  const commit = (files) => {
    for (const file of files) {
      mkdirSync(join(repo, dirname(file)), { recursive: true });
      writeFileSync(join(repo, file), `${Math.random()}`);
    }
    git('add', '-A');
    git('commit', '-qm', 'x');
    return git('rev-parse', 'HEAD');
  };
  git('init', '-q');
  let live = commit(['README.md']);
  for (const [files, wanted] of [[[...SHIPPED, ...NOT_SHIPPED], SHIPPED], [NOT_SHIPPED, []]]) {
    const next = commit(files);
    for (const diff of diffs) {
      const out = execFileSync('bash', ['-euo', 'pipefail', '-c', `${list}\n${diff}\nprintf '%s\\n' "$changed"`],
        { cwd: repo, env: { ...env, live_commit: live, COMMIT: next }, encoding: 'utf8' });
      assert.deepEqual(out.trim().split('\n').filter(Boolean).sort(), [...wanted].sort(), diff);
    }
    live = next;
  }
});
