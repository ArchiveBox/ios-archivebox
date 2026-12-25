import { readFileSync, appendFileSync } from 'node:fs';
import { createPrivateKey, sign } from 'node:crypto';
import { setTimeout } from 'node:timers/promises';

// Signing is complete before this runs. Beta groups control who can test the
// distribution-signed build; betaAppReviewSubmissions is TestFlight review,
// not public App Store submission (which can use the same uploaded build).
const env = process.env;
const review = process.argv.includes('--review');
const key = createPrivateKey(review ? env.ASC_PRIVATE_KEY : readFileSync(env.ASC_KEY_PATH));
const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
async function api(path, method = 'GET', body) {
  // Short-lived JWTs are regenerated while Apple processes the uploaded builds.
  const now = Math.floor(Date.now() / 1000);
  const payload = `${encode({ alg: 'ES256', kid: env.ASC_KEY_ID, typ: 'JWT' })}.${encode({ iss: env.ASC_ISSUER_ID, iat: now, exp: now + 600, aud: 'appstoreconnect-v1' })}`;
  const token = `${payload}.${sign('sha256', Buffer.from(payload), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url')}`;
  const response = await fetch(`https://api.appstoreconnect.apple.com/v1/${path}`, {
    method, redirect: 'error', signal: AbortSignal.timeout(30_000),
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!response.ok) {
    const text = await response.text();
    const error = new Error(`${method} ${path}: ${response.status} ${text}`);
    if (review && path === 'betaAppReviewSubmissions' && method === 'POST' && response.status === 422) {
      const errors = JSON.parse(text).errors;
      if (Array.isArray(errors) && errors.length === 1) error.code = errors[0].code;
    }
    throw error;
  }
  return response.status === 204 ? undefined : response.json();
}

const group = (await api(`betaGroups/${env.ASC_GROUP_ID}?include=app`)).data;
if (!group.attributes.isInternalGroup || group.relationships.app.data.id !== env.ASC_APP_ID) {
  throw new Error('Configured group must be an internal group belonging to ArchiveBox.');
}
const publicGroup = env.ASC_PUBLIC_GROUP_ID ? (await api(`betaGroups/${env.ASC_PUBLIC_GROUP_ID}?include=app`)).data : null;
if (publicGroup && (publicGroup.attributes.isInternalGroup || !publicGroup.attributes.publicLinkEnabled || publicGroup.relationships.app.data.id !== env.ASC_APP_ID)) {
  throw new Error('External group must belong to this app and have its public link enabled.');
}

async function verifyAssignment(build, groupId) {
  let page = `betaGroups/${groupId}/relationships/builds?limit=200`;
  let assigned = false;
  while (page && !assigned) {
    const members = await api(page);
    assigned = members.data.some(item => item.id === build.id);
    const next = members.links?.next;
    if (next && !next.startsWith('https://api.appstoreconnect.apple.com/v1/')) throw new Error('Unexpected API pagination origin.');
    page = next?.slice('https://api.appstoreconnect.apple.com/v1/'.length);
  }
  if (!assigned) throw new Error('TestFlight group assignment was not confirmed.');
}

async function externalReview(build, detail) {
  let state = detail.attributes.externalBuildState;
  if (state === 'READY_FOR_BETA_SUBMISSION') {
    if (!review && env.QUEUE_BETA_REVIEW === 'true') return 'queued for scheduled beta review';
    await api('betaAppReviewSubmissions', 'POST', { data: { type: 'betaAppReviewSubmissions', relationships: { build: { data: { type: 'builds', id: build.id } } } } });
    state = (await api(`builds/${build.id}/buildBetaDetail`)).data.attributes.externalBuildState;
  }
  if (!['WAITING_FOR_BETA_REVIEW', 'IN_BETA_REVIEW', 'IN_BETA_TESTING', 'BETA_APPROVED'].includes(state)) {
    throw new Error(`External beta testing requires attention: ${state}`);
  }
  return state;
}

if (review) {
  if (!publicGroup) throw new Error('Missing external TestFlight group');
  // Use the public group's actual membership as the queue. Never submit an
  // arbitrary upload, or fall back to an older build after a newer review.
  for (const platform of ['IOS', 'MAC_OS']) {
    const query = new URLSearchParams({
      'filter[app]': env.ASC_APP_ID, 'filter[betaGroups]': publicGroup.id,
      'filter[preReleaseVersion.platform]': platform, 'filter[expired]': 'false',
      include: 'preReleaseVersion,buildBetaDetail,betaGroups', sort: '-uploadedDate', limit: '1',
    });
    const result = await api(`builds?${query}`);
    const build = result.data[0];
    if (!build) throw new Error(`No active external ${platform} build`);
    const version = result.included.find(item => item.type === 'preReleaseVersions' && item.id === build.relationships.preReleaseVersion.data.id);
    const detail = result.included.find(item => item.type === 'buildBetaDetails' && item.id === build.relationships.buildBetaDetail.data.id);
    const groups = build.relationships.betaGroups.data.map(item => item.id);
    if (version.attributes.platform !== platform || build.attributes.processingState !== 'VALID' ||
        !groups.includes(group.id) || !groups.includes(publicGroup.id)) {
      throw new Error(`Unverified ${platform} build for beta review`);
    }
    const label = `${platform} ${version.attributes.version} (${build.attributes.version})`;
    try {
      console.log(`${label}: ${await externalReview(build, detail)}`);
    } catch (error) {
      // Both platforms share Apple's quota. One may consume the last slot.
      // Keep the group assignment so the next scheduled run can submit its
      // newest build without uploading it again. Manual submissions still fail.
      if (error.code !== 'ENTITY_UNPROCESSABLE.SUBMISSION_LIMIT_REACHED') throw error;
      await verifyAssignment(build, publicGroup.id);
      const message = `${label} remains queued for scheduled TestFlight review. Apple reached its submission limit.`;
      console.warn(`::warning::${message}`);
      if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${message}\n\n`);
    }
  }
  process.exit(0);
}
const pending = new Set(env.RELEASE_PLATFORM === 'both' ? ['IOS', 'MAC_OS'] : [env.RELEASE_PLATFORM === 'iOS' ? 'IOS' : 'MAC_OS']);
async function releaseBuilds() {
  const query = new URLSearchParams({ 'filter[app]': env.ASC_APP_ID, 'filter[version]': env.RELEASE_BUILD, include: 'preReleaseVersion,buildBetaDetail,betaGroups', limit: '20' });
  return api(`builds?${query}`);
}

function releaseVersion(result, build) {
  const version = result.included?.find(item => item.type === 'preReleaseVersions' && item.id === build.relationships.preReleaseVersion.data.id)?.attributes;
  return build.attributes.version === env.RELEASE_BUILD && version?.version === env.RELEASE_VERSION ? version : null;
}

// A scheduled guest update can already have delivered the iOS half of
// this immutable release candidate. The distribution pass below still
// checks processing, internal readiness and group membership for both.
if (process.argv.includes('--uploaded')) {
  const result = await releaseBuilds();
  for (const build of result.data) {
    const version = releaseVersion(result, build);
    if (!version || !pending.has(version.platform)) continue;
    if (build.attributes.processingState !== 'VALID' || build.attributes.expired) {
      throw new Error(`${version.platform} build ${env.RELEASE_BUILD} exists but is not available for testing`);
    }
    console.log(version.platform === 'IOS' ? 'iOS' : 'macOS');
  }
  process.exit(0);
}

// Xcode/altool reporting upload success only means Apple received the package.
// Require the exact marketing version + build + platform to process as VALID;
// iOS acceptance must never conceal a rejected Mac delivery. Some rejected
// deliveries never enter this builds endpoint, so timeout means investigate
// the App Store Connect delivery/email, not automatically upload another build.
const publicErrors = [];
const deadline = Date.now() + 60 * 60 * 1000;
while (pending.size && Date.now() < deadline) {
  const result = await releaseBuilds();
  for (const build of result.data) {
    const version = releaseVersion(result, build);
    if (!version || !pending.has(version.platform)) continue;
    const state = build.attributes.processingState;
    if (state === 'FAILED' || state === 'INVALID') throw new Error(`${version.platform} build processing ${state}`);
    if (state !== 'VALID') continue;
    // This client uses only platform HTTPS/TLS; it ships no custom cryptography.
    if (build.attributes.usesNonExemptEncryption == null) {
      await api(`builds/${build.id}`, 'PATCH', { data: { type: 'builds', id: build.id, attributes: { usesNonExemptEncryption: false } } });
    }
    // A VALID upload can still be processing in TestFlight. Use the exact
    // build's internal testing state before assigning it to a beta group.
    const detailId = build.relationships.buildBetaDetail?.data?.id;
    const internal = result.included?.find(item => item.type === 'buildBetaDetails' && item.id === detailId)?.attributes.internalBuildState;
    if (internal === 'PROCESSING_EXCEPTION' || internal === 'EXPIRED') {
      throw new Error(`${version.platform} internal TestFlight: ${internal}`);
    }
    if (internal !== 'READY_FOR_BETA_TESTING' && internal !== 'IN_BETA_TESTING') {
      console.log(`${version.platform} internal TestFlight: ${internal ?? 'awaiting build beta details'}`);
      continue;
    }
    // Automatic distribution may already have added this build. Always
    // confirm membership from the group's side before reporting success.
    if (!build.relationships.betaGroups?.data?.some(item => item.id === env.ASC_GROUP_ID)) {
      await api(`builds/${build.id}/relationships/betaGroups`, 'POST', { data: [{ type: 'betaGroups', id: env.ASC_GROUP_ID }] });
    }
    await verifyAssignment(build, group.id);
    const message = `${version.platform} ${env.RELEASE_VERSION} (${env.RELEASE_BUILD}) assigned to ${group.attributes.name}`;
    console.log(message);
    if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${message}\n\n`);
    if (publicGroup) {
      // Check both platforms even when external assignment fails on one.
      try {
        const localizations = (await api(`builds/${build.id}/betaBuildLocalizations`)).data;
        if (!localizations.some(item => item.attributes.locale === 'en-US')) {
          await api('betaBuildLocalizations', 'POST', { data: { type: 'betaBuildLocalizations', attributes: { locale: 'en-US', whatsNew: `ArchiveBox ${env.RELEASE_VERSION}: test server configuration, embedded archive browsing, share-sheet URL saving and Safari extension integration. Report issues at https://github.com/ArchiveBox/ios-archivebox/issues` }, relationships: { build: { data: { type: 'builds', id: build.id } } } } });
        }
        if (!build.relationships.betaGroups?.data?.some(item => item.id === publicGroup.id)) {
          await api(`betaGroups/${publicGroup.id}/relationships/builds`, 'POST', { data: [{ type: 'builds', id: build.id }] });
        }
        const detail = (await api(`builds/${build.id}/buildBetaDetail`)).data;
        await api(`buildBetaDetails/${detail.id}`, 'PATCH', { data: { type: 'buildBetaDetails', id: detail.id, attributes: { autoNotifyEnabled: true } } });
        await verifyAssignment(build, publicGroup.id);
        const state = await externalReview(build, detail);
        const external = `${version.platform} external TestFlight: ${state}. Invitation: ${publicGroup.attributes.publicLink}`;
        console.log(external);
        if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${external}\n\n`);
      } catch (error) {
        const message = `${version.platform} external TestFlight: ${error.message}`;
        console.error(message);
        publicErrors.push(new Error(message, { cause: error }));
        if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${message}\n\n`);
      }
    }
    pending.delete(version.platform);
  }
  if (pending.size) {
    console.log(`Waiting for Apple processing: ${[...pending].join(', ')}`);
    await setTimeout(60_000);
  }
}
if (pending.size) throw new Error(`Apple processing did not finish within one hour: ${[...pending].join(', ')}. Check App Store Connect before uploading again.`);

if (publicErrors.length) throw new AggregateError(publicErrors, "Internal assignment completed; external TestFlight distribution requires attention. Reuse these uploaded builds.");
