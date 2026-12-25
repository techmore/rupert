import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { constants, createHash, generateKeyPairSync, privateEncrypt } from 'node:crypto';
import { createRequire } from 'node:module';
import { verifyBackports } from '../scripts/security-backports.mjs';
const require = createRequire(import.meta.url);
const forge = require('node-forge');
const expoCliRequire = createRequire(require.resolve('expo/package.json'));
const expoCliRoot = dirname(expoCliRequire.resolve('@expo/cli/package.json'));

test('backports match the reviewed upstream versions and source hashes', () => {
  verifyBackports();
});

test('braces left the Expo 58.1 tree; a copy that returns needs its backport restored', () => {
  // Nothing in the Expo 58.1.4 tree depends on micromatch, so braces 3.0.3 and its local backport are gone.
  // If any package brings one back, restore the backport and its regression tests from git history first.
  for (const name of ['braces', 'micromatch', 'fill-range']) {
    assert.deepEqual(lockedCopies(name).map(([path]) => path), []);
    assert.deepEqual(lockedDependents(name), []);
    assert.throws(() => require.resolve(`${name}/package.json`), { code: 'MODULE_NOT_FOUND' });
  }
});

test('RSA verification accepts valid signatures and rejects hidden DigestAlgorithm data', () => {
  const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const key = forge.pki.publicKeyFromPem(publicKey.export({ type: 'spki', format: 'pem' }).toString());
  const signingKey = forge.pki.privateKeyFromPem(privateKey.export({ type: 'pkcs1', format: 'pem' }).toString());
  const md = forge.md.sha256.create().update('Rupert employee mobile verification', 'utf8');
  const digest = md.digest().getBytes();
  assert.equal(key.verify(digest, signingKey.sign(md)), true);
  assert.equal(key.verify(forge.md.sha256.create().update('different message').digest().getBytes(), signingKey.sign(md)), false);
  const { asn1 } = forge;
  const node = (type, constructed, value) => asn1.create(asn1.Class.UNIVERSAL, type, constructed, value);
  const oid = () => node(asn1.Type.OID, false, asn1.oidToDer(forge.pki.oids.sha256).getBytes());
  const nullNode = value => node(asn1.Type.NULL, false, value);
  const signedInfo = algorithmChildren => {
    const info = node(asn1.Type.SEQUENCE, true, [node(asn1.Type.SEQUENCE, true, algorithmChildren), node(asn1.Type.OCTETSTRING, false, digest)]);
    return privateEncrypt({ key: privateKey, padding: constants.RSA_PKCS1_PADDING }, Buffer.from(asn1.toDer(info).getBytes(), 'binary')).toString('binary');
  };
  assert.equal(key.verify(digest, signedInfo([oid()])), true, 'SHA-256 permits absent NULL');
  assert.equal(key.verify(digest, signedInfo([oid(), nullNode('')])), true);
  for (const children of [
    [oid(), nullNode(''), node(asn1.Type.OCTETSTRING, false, 'hidden bytes')],
    [oid(), nullNode('hidden bytes')]
  ]) {
    assert.throws(() => key.verify(digest, signedInfo(children)), /ASN\.1 object|DigestInfo/);
  }
});

const atLeast = (version, minimum) => {
  const [a, b] = [version, minimum].map(v => v.split('.').map(Number));
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] > b[i];
  return true;
};
const resolvedFrom = (consumer, name) => createRequire(consumer)(`${name}/package.json`).version;
const consumers = {
  'node-forge': [require.resolve('@expo/code-signing-certificates/package.json'), join(expoCliRoot, 'package.json')],
  minimatch: [require.resolve('@expo/fingerprint/package.json')]
};
const lock = JSON.parse(readFileSync(new URL('../package-lock.json', import.meta.url), 'utf8'));
const lockedCopies = name => Object.entries(lock.packages).filter(([path]) => path === `node_modules/${name}` || path.endsWith(`/node_modules/${name}`));
const lockedDependents = name => Object.entries(lock.packages).filter(([, entry]) => ['dependencies', 'optionalDependencies', 'peerDependencies']
  .some(kind => entry[kind]?.[name])).map(([path]) => path);

test('Expo build tooling resolves fixed node-forge, minimatch and cross-spawn releases', () => {
  // node-forge 1.4.1+ fixes GHSA-5x38/hqq3/8hrf/jc66/7wch/5cwg/525v/6wvx/4487/h6cr/4642; 1.4.2 adds the
  // canonical DigestInfo check that supersedes the local GHSA-86w9 backport. minimatch 11.0.1 fixes
  // GHSA-g3hv-75wg-m249 (forced by overrides; @expo/fingerprint still declares ^10).
  for (const [name, minimum] of [['node-forge', '1.4.4'], ['minimatch', '11.0.8'], ['cross-spawn', '7.1.1']]) {
    for (const consumer of consumers[name] ?? []) {
      const version = resolvedFrom(consumer, name);
      assert.ok(atLeast(version, minimum), `${consumer} resolves ${name} ${version}, below ${minimum}`);
    }
    for (const [path, entry] of lockedCopies(name)) assert.ok(atLeast(entry.version, minimum), `${path} locks ${name} ${entry.version}, below ${minimum}`);
  }
});

test('glob and zod left the Expo 58.0.25 tree; any copy that returns must be a fixed release', () => {
  // Expo CLI 58.1.20 globs with tinyglobby and takes zod from its optional MCP host, so neither package is
  // installed. The overrides in package.json stay as a guard: glob 14.0.2 fixes GHSA-3g3m-2fjr-6pw4 and
  // zod 4.6.6 fixes GHSA-mrhx-c7xc-m3w5.
  for (const [name, minimum] of [['glob', '14.0.2'], ['zod', '4.6.6']]) {
    assert.deepEqual(lockedDependents(name), [], `${name} has a dependent again: restore its regression tests`);
    for (const [path, entry] of lockedCopies(name)) assert.ok(atLeast(entry.version, minimum), `${path} locks ${name} ${entry.version}, below ${minimum}`);
    assert.ok(atLeast(JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')).overrides[name], minimum));
  }
});

test('deepmerge is gone and the Expo config merge that replaced it ignores own __proto__ keys', () => {
  // GHSA-gcqx-w48m-w2h4 has no fixed deepmerge release, so 4.3.1 carried a local backport. @expo/config
  // 58.0.12 merges with its own mergeConfig instead and the package is no longer installed. If any package
  // brings deepmerge back, restore the backport and its advisory allowance before accepting it.
  assert.deepEqual(lockedCopies('deepmerge').map(([path]) => path), []);
  assert.deepEqual(lockedDependents('deepmerge'), []);
  assert.throws(() => require.resolve('deepmerge/package.json'), { code: 'MODULE_NOT_FOUND' });
  assert.throws(() => createRequire(require.resolve('@expo/config/package.json')).resolve('deepmerge/package.json'), { code: 'MODULE_NOT_FOUND' });
  const { mergeConfig } = require(join(dirname(require.resolve('@expo/config/package.json')), 'build/mergeConfig.js'));
  const poisonedTarget = JSON.parse('{"__proto__":{"injected":true},"a":1,"nested":{"x":1}}');
  const poisonedSource = JSON.parse('{"__proto__":{"injected":true},"b":2,"nested":{"__proto__":{"injected":true},"y":2}}');
  for (const result of [mergeConfig(poisonedTarget, {}), mergeConfig({}, poisonedSource), mergeConfig(poisonedTarget, poisonedSource)]) {
    assert.equal(Object.getPrototypeOf(result), Object.prototype);
    assert.equal(result.injected, undefined);
    assert.equal(Object.getPrototypeOf(result.nested), Object.prototype);
    assert.equal(result.nested.injected, undefined);
  }
  assert.equal(({}).injected, undefined);
  const symbol = Symbol('kept');
  assert.deepEqual(mergeConfig({ name: 'app', plugins: ['a'], ios: { bundleIdentifier: 'x' } }, { plugins: ['b'], ios: { buildNumber: '2' } }),
    { name: 'app', plugins: ['a', 'b'], ios: { bundleIdentifier: 'x', buildNumber: '2' } });
  assert.equal(mergeConfig({}, { [symbol]: 1 })[symbol], 1);
});

test('Expo fingerprint matching still behaves under minimatch 11', () => {
  const { isIgnoredPath } = require('@expo/fingerprint/build/utils/Path.js');
  assert.equal(isIgnoredPath('android/build/out.ts', ['**/android/build/**/*']), true);
  assert.equal(isIgnoredPath('src/a.ts', ['**/android/build/**/*']), false);
  assert.equal(isIgnoredPath('ios/keep.txt', ['ios/**/*', '!ios/keep.txt']), false);
  assert.equal(isIgnoredPath('.env', ['**/.env']), true);
});

test('Xcode generates unique project identifiers without the retired UUID dependency', () => {
  const xcode = require('xcode');
  assert.equal(require('xcode/package.json').dependencies.uuid, undefined);
  const project = xcode.project('/unused/test.pbxproj');
  project.hash = { project: { objects: {} } };
  const identifiers = Array.from({ length: 20 }, () => project.generateUuid());
  identifiers.forEach(id => assert.match(id, /^[A-F0-9]{24}$/));
  assert.equal(new Set(identifiers).size, identifiers.length);
});


test('installer fails closed on skipped, tampered or unknown upstream source', () => {
  const root = mkdtempSync(join(tmpdir(), 'rupert-security-'));
  try {
    const put = (relative, data) => { const path = join(root, relative); mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, data); };
    // No backport is active today, so a made-up package keeps the installer itself covered.
    const sha256 = text => createHash('sha256').update(text).digest('hex');
    const before = 'module.exports = 1;\n';
    const after = 'module.exports = 2;\n';
    const added = 'module.exports = 3;\n';
    const manifest = { advisories: {}, changes: [
      { package: 'sample', version: '1.0.0', path: 'lib/added.js', before_sha256: null, after_sha256: sha256(added), content: added },
      { package: 'sample', version: '1.0.0', path: 'lib/index.js', before_sha256: sha256(before), after_sha256: sha256(after), find: '= 1;', replace: '= 2;' }
    ] };
    put('package.json', '{}');
    put('scripts/security-backports.mjs', readFileSync(new URL('../scripts/security-backports.mjs', import.meta.url)));
    put('security/backports.json', JSON.stringify(manifest));
    put('node_modules/sample/package.json', JSON.stringify({ version: '1.0.0' }));
    put('node_modules/sample/lib/index.js', before);
    const run = (...args) => spawnSync(process.execPath, [join(root, 'scripts/security-backports.mjs'), ...args], { encoding: 'utf8' });
    symlinkSync('scripts', join(root, 'scripts-link'), 'dir');
    const viaLink = spawnSync(process.execPath, [join(root, 'scripts-link/security-backports.mjs')], { encoding: 'utf8' });
    assert.notEqual(viaLink.status, 0, 'a symlinked script path must still verify the backports');
    assert.match(viaLink.stderr, /Security backport missing or altered/);
    assert.notEqual(run().status, 0, 'skipping postinstall cannot pass verification');
    assert.equal(run('--apply').status, 0);
    assert.equal(run('--apply').status, 0, 'application is idempotent');
    assert.equal(run().status, 0);
    assert.equal(readFileSync(join(root, 'node_modules/sample/lib/index.js'), 'utf8'), after);
    assert.equal(readFileSync(join(root, 'node_modules/sample/lib/added.js'), 'utf8'), added);
    put('node_modules/sample/lib/index.js', 'unrecognized source');
    assert.notEqual(run().status, 0, 'tampering cannot pass verification');
    assert.notEqual(run('--apply').status, 0, 'unknown source is never overwritten');
    assert.equal(readFileSync(join(root, 'node_modules/sample/lib/index.js'), 'utf8'), 'unrecognized source');
    put('node_modules/sample/lib/index.js', before);
    put('node_modules/sample/package.json', JSON.stringify({ version: '1.0.1' }));
    assert.notEqual(run('--apply').status, 0, 'an unreviewed version is never patched');
  } finally { rmSync(root, { recursive: true, force: true }); }
});
