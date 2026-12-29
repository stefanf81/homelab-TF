import assert from 'node:assert/strict';
import { readFileSync, realpathSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

// Use the pinned npm package selected by validate-renovate.sh. These internals
// make the check exercise Renovate's actual sorting and classification.
const dist = dirname(realpathSync(process.argv[2]));
const { RegExpVersioningApi } = await import(pathToFileURL(join(dist, 'modules/versioning/regex/index.js')));
const { classifyRelease } = await import(pathToFileURL(join(dist, 'workers/repository/process/lookup/update-type.js')));
const { packageRules } = JSON.parse(readFileSync('.github/renovate.json', 'utf8'));

for (const [image, current, updates] of [
  ['abuseipdb-sync', '1.2.3-r9', [
    ['1.2.3-r10', 'patch'],
    ['1.2.4-r1', 'patch'],
    ['1.3.0-r1', 'minor'],
    ['2.0.0-r1', 'major'],
  ]],
  ['taskflow-caddy-coraza', '2.11.9-coraza2.7.1-r26', [
    ['2.11.9-coraza2.7.1-r27', 'patch'],
    ['2.11.9-coraza2.8.0-r27', 'patch'],
    ['2.11.9-coraza3.0.0-r27', 'patch'],
    ['2.12.0-coraza2.7.1-r27', 'minor'],
    ['3.0.0-coraza2.7.1-r27', 'major'],
  ]],
]) {
  const packageName = `ghcr.io/stefanf81/${image}`;
  const rule = packageRules.find(({ matchPackageNames, versioning }) =>
    versioning && matchPackageNames?.includes(packageName));
  assert.ok(rule?.versioning.startsWith('regex:'), `${packageName}: missing regex versioning rule`);
  const versioning = new RegExpVersioningApi(rule.versioning.slice('regex:'.length));
  assert.ok(!versioning.isVersion('latest'), `${packageName}: latest must not be a version`);
  assert.ok(!versioning.isVersion(current.replace(/-r\d+$/, '')), `${packageName}: a revision is required`);

  for (const [next, updateType] of updates) {
    const change = `${packageName}: ${current} -> ${next}`;
    assert.ok(versioning.isCompatible(next, current), `${change} should be compatible`);
    assert.ok(versioning.isGreaterThan(next, current), `${change} should move the pin forward`);
    assert.equal(classifyRelease(versioning, current, next), updateType, change);
  }
  console.log(`OK ${packageName}: ${updates.length} version updates classified`);
}
