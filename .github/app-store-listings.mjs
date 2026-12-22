// TestFlight has a single app description per language across iOS and macOS.
// Never change build assignments, review submissions or release dates here.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { sign } from 'node:crypto';

const { RUNNER_TEMP, ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY } = process.env;
const ios = JSON.parse(readFileSync(`${RUNNER_TEMP}/ios-listing.json`));
const mac = JSON.parse(readFileSync(`${RUNNER_TEMP}/listing.json`));
assert.equal(ios.appId, '6769185501');
const locales = ['ar-SA', 'de-DE', 'en-US', 'es-ES', 'fr-FR', 'ru', 'zh-Hans'];
assert.deepEqual(Object.keys(ios.locales).sort(), locales);
assert.deepEqual(Object.values(mac.storeLocales).sort(), locales);

const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
const now = Math.floor(Date.now() / 1000);
const payload = encode({ alg: 'ES256', kid: ASC_KEY_ID, typ: 'JWT' }) + '.' +
  encode({ iss: ASC_ISSUER_ID, iat: now, exp: now + 600, aud: 'appstoreconnect-v1' });
const signature = sign('sha256', Buffer.from(payload), { key: ASC_PRIVATE_KEY, dsaEncoding: 'ieee-p1363' });
async function api(path, method = 'GET', data) {
  const response = await fetch(`https://api.appstoreconnect.apple.com/v1/${path}`, {
    method, redirect: 'error', signal: AbortSignal.timeout(30000),
    headers: { Authorization: `Bearer ${payload}.${signature.toString('base64url')}`, 'Content-Type': 'application/json' },
    body: data && JSON.stringify({ data }),
  });
  const result = await response.json();
  if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${JSON.stringify(result.errors)}`);
  return result.data;
}

const app = await api(`apps/${ios.appId}`);
assert.equal(app.attributes.bundleId, 'io.archivebox.ArchiveBox');
assert.equal(app.attributes.primaryLocale, 'en-US');
const type = 'betaAppLocalizations';
const list = () => api(`apps/${ios.appId}/${type}?limit=50`);
const previous = await list();
const primary = previous.find(row => row.attributes.locale === app.attributes.primaryLocale);
for (const locale of locales) {
  const current = previous.find(row => row.attributes.locale === locale);
  const description = ios.locales[locale].description;
  assert.ok(description.trim() && description.length <= 4000);
  if (!current) {
    // Keep the same tester feedback destination when adding a language.
    const { feedbackEmail, marketingUrl, privacyPolicyUrl } = primary.attributes;
    await api(type, 'POST', {
      type, attributes: { locale, description, feedbackEmail, marketingUrl, privacyPolicyUrl },
      relationships: { app: { data: { type: 'apps', id: ios.appId } } },
    });
  } else if (current.attributes.description !== description) {
    await api(`${type}/${current.id}`, 'PATCH', { type, id: current.id, attributes: { description } });
  }
}
const beta = await list();
for (const locale of locales) {
  const saved = beta.find(row => row.attributes.locale === locale);
  assert.equal(saved?.attributes.description, ios.locales[locale].description, locale);
  console.log('Verified TestFlight', locale);
}

// Report the current release separately for each platform. A Safari pin can
// land before the new builds finish processing, so never enqueue a build here.
const release = JSON.parse(readFileSync('release.json'));
const builds = await api(`builds?filter[app]=${ios.appId}&sort=-uploadedDate&limit=20`);
for (const build of builds.filter(row => row.attributes.version.startsWith(release.build + '.'))) {
  const version = await api(`builds/${build.id}/preReleaseVersion`);
  if (version.attributes.version !== release.version) continue;
  const detail = await api(`builds/${build.id}/buildBetaDetail`);
  console.log(version.attributes.platform, release.version, build.attributes.version,
    detail.attributes.internalBuildState, detail.attributes.externalBuildState);
}

if (process.env.EDIT_STORE_DRAFTS === 'true') await editStoreDrafts();

async function editStoreDrafts() {
  const editable = ({ attributes }) =>
    ['PREPARE_FOR_SUBMISSION', 'DEVELOPER_REJECTED', 'METADATA_REJECTED', 'REJECTED'].includes(attributes.appStoreState);
  const versions = (await api(`apps/${ios.appId}/appStoreVersions?limit=50`)).filter(editable);
  if (!versions.length) console.log('No editable App Store drafts.');
  // Creating a version localization first would copy the English name, which
  // Apple reserves for a different publisher in these storefronts. Reuse the
  // existing international name and never rename an existing localization.
  const infos = await api(`apps/${ios.appId}/appInfos`);
  for (const info of infos.filter(editable)) {
    const type = 'appInfoLocalizations';
    const list = () => api(`appInfos/${info.id}/${type}?limit=50`);
    const names = await list();
    const international = names.find(row => row.attributes.locale === 'es-ES').attributes.name;
    assert.equal(international, names.find(row => row.attributes.locale === 'zh-Hans').attributes.name);
    for (const locale of locales) {
      if (names.some(row => row.attributes.locale === locale)) continue;
      await api(type, 'POST', {
        type, attributes: { locale, name: international },
        relationships: { appInfo: { data: { type: 'appInfos', id: info.id } } },
      });
    }
    const saved = (await list()).map(row => row.attributes.locale);
    assert.ok(locales.every(locale => saved.includes(locale)));
    console.log('Verified app names', saved);
  }
  for (const { id, attributes: { platform, versionString } } of versions) {
    if (!['IOS', 'MAC_OS'].includes(platform)) continue;
    console.log('Editing', platform, versionString);
    const type = 'appStoreVersionLocalizations';
    const list = () => api(`appStoreVersions/${id}/${type}?limit=50`);
    const previous = await list();
    const expected = new Map();
    for (const [key, locale] of Object.entries(mac.storeLocales)) {
      const { description, keywords } = platform === 'IOS' ? ios.locales[locale] : mac.locales[key];
      assert.ok(description.trim() && keywords.trim() && keywords.length <= 100);
      const attributes = { description, keywords, supportUrl: ios.supportUrl, marketingUrl: ios.marketingUrl };
      expected.set(locale, attributes);
      const current = previous.find(row => row.attributes.locale === locale);
      if (!current) {
        await api(type, 'POST', {
          type, attributes: { ...attributes, locale },
          relationships: { appStoreVersion: { data: { type: 'appStoreVersions', id } } },
        });
      } else if (Object.entries(attributes).some(([field, value]) => current.attributes[field] !== value)) {
        await api(`${type}/${current.id}`, 'PATCH', { type, id: current.id, attributes });
      }
    }
    const saved = await list();
    for (const [locale, attributes] of expected) {
      const row = saved.find(item => item.attributes.locale === locale);
      assert.ok(row, `Missing ${platform} ${locale}`);
      for (const [key, value] of Object.entries(attributes)) assert.equal(row.attributes[key], value, `${locale} ${key}`);
      // Locales without an override inherit the primary language's screenshot sets.
      const sets = await api(`${type}/${row.id}/appScreenshotSets?include=appScreenshots`);
      const counts = sets.map(set => [set.attributes.screenshotDisplayType, set.relationships.appScreenshots.data.length]);
      if (locale === app.attributes.primaryLocale) {
        const devices = platform === 'IOS' ? ['APP_IPHONE_', 'APP_IPAD_'] : ['APP_DESKTOP'];
        for (const device of devices) {
          assert.ok(counts.some(([display, count]) => display.startsWith(device) && count > 0), `Missing ${device} screenshots`);
        }
      }
      console.log('Verified', platform, locale, counts.length ? counts : 'inherits en-US images');
    }
  }
}
