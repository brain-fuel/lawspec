import {test} from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {canonReport} from '../host.mjs';

const node = {platform: 'win32', arch: 'x64', execPath: '/n/node', version: 'v22.1.0'};

// The host reports what it found; the core chooses the provider
// (src/LawSpec/App/CanonProvider.hs).
test('the host reports its node and the ricestax package where it has no native Canon', () =>
{
  const found = name => (name === 'ricestax' ? '/pkg/ricestax' : null);
  assert.deepEqual(canonReport({}, found, node), {
    found: {
      os: 'win32',
      node: {path: '/n/node', version: 'v22.1.0'},
      ricestax: {path: '/pkg/ricestax'},
    },
  });
});

test('the host reports the native package and the explicit bundle apart', () =>
{
  const found = name =>
    name === '@goforgedev/canon-linux-x64' ? '/pkg/canon' : null;
  const report = canonReport(
    {LAWSPEC_CANON: '/my/bundle'},
    found,
    {...node, platform: 'linux'},
  );
  assert.deepEqual(report.found.explicit, path.resolve('/my/bundle'));
  assert.deepEqual(report.found.native, {bundle: path.resolve('/pkg/canon')});
  assert.equal(report.found.os, 'linux');
  assert.equal(report.found.ricestax, undefined);
});

test('an empty LAWSPEC_CANON is no explicit bundle', () =>
{
  const report = canonReport({LAWSPEC_CANON: ''}, () => null, node);
  assert.equal('explicit' in report.found, false);
  assert.equal('native' in report.found, false);
});
