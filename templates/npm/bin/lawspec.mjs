#!/usr/bin/env node
// The lawspec CLI: the Node host of the LawSpec core
// (docs/reference/host-effects.md). Every command runs in the core
// (host-core.wasm); this file only gathers the invocation and the host
// performs the effects the core asks for (host.mjs, worker.mjs). It holds
// no LawSpec logic. ref:DEC-host-effect-abi ref:DEC-haskell-application-port
// ref:DEC-native-canon
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {corePath as corePathOf} from '../core-path.mjs';
import {canonReport, runCore} from '../host.mjs';

const packageRoot = fileURLToPath(new URL('..', import.meta.url));
const corePath =
  process.env.LAWSPEC_HOST_CORE ?? path.join(packageRoot, 'host-core.wasm');
// The package resources lawspec learn serves: LAWSPEC_RESOURCES, or this
// package.
const resources = corePathOf(
  process.platform,
  path.resolve(process.env.LAWSPEC_RESOURCES || packageRoot),
);
// The Canon lawspec project runs is chosen by the core
// (src/LawSpec/App/CanonProvider.hs) from what this host finds: the bundle
// LAWSPEC_CANON names, the optional @goforgedev/canon-<platform> package
// (the native provider), this Node and the optional ricestax package (the
// node-hosted provider, where there is no native Canon, as on Windows).
// The host only finds them. ref:DEC-native-canon
const packages = createRequire(import.meta.url);
const packageDirectory = name =>
{
  try
  {
    return path.dirname(packages.resolve(`${name}/package.json`));
  }
  catch
  {
    return null;
  }
};
const canon = canonReport(process.env, packageDirectory, process);
// The core names its compiler cache folder by the module it runs, and keys
// native test results by that module and the host that runs it.
const build = createHash('sha256').update(readFileSync(corePath)).digest('hex');
const outcome = await runCore(corePath, {
  abi: 2,
  argv: process.argv.slice(2),
  cwd: corePathOf(process.platform, process.cwd()),
  build,
  host: {kind: 'node', version: process.version},
  resources,
  tools: {canon},
});
if (typeof outcome.exit === 'number')
{
  process.exitCode = outcome.exit;
}
else
{
  // No command answers notPorted since the port completed; the outcome
  // stays in ABI 2, and this host has nothing to fall back to.
  process.stderr.write(
    `lawspec: ${outcome.notPorted ?? outcome.error?.message ?? 'no outcome'}\n`,
  );
  process.exitCode = typeof outcome.notPorted === 'string' ? 69 : 1;
}
