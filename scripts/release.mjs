// Reserve one immutable source/version pair, then publish only its verified binaries.
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync, appendFileSync } from 'node:fs';
const run = (cmd, args) => execFileSync(cmd, args, { encoding: 'utf8', stdio: ['pipe', 'pipe', 'inherit'] }).trim();
const git = (...args) => run('git', args);
const repo = process.env.GITHUB_REPOSITORY || 'ArchiveBox/ios-archivebox';
const gh = (...args) => run('gh', args);
const output = values => {
  console.log(JSON.stringify(values));
  if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, Object.entries(values).map(([k,v]) => `${k}=${v}\n`).join(''));
};
const versionPattern = /^v(\d+)\.(\d+)\.(\d+)$/;
const compare = (a,b) => { for (let i=0;i<3;i++) { const d=Number(a[i])-Number(b[i]); if(d) return d; } return 0; };
// Release notes and historical asset lists already exceed Node's stdout
// buffer. Keep pagination (including drafts), fetching assets only for the
// candidate whose uploaded bytes we need to verify.
const listReleases = () => gh('api', '--paginate', `repos/${repo}/releases?per_page=100`,
  '--jq', '.[] | {id, tag_name, draft} | @json')
  .split('\n').filter(Boolean).map(line => JSON.parse(line));
const releases = listReleases()
  .filter(r => !r.draft && versionPattern.test(r.tag_name))
  .sort((a,b) => compare(b.tag_name.match(versionPattern).slice(1), a.tag_name.match(versionPattern).slice(1)));
const previous = releases[0]?.tag_name;
if (process.argv[2] === 'prepare') {
  git('fetch', 'origin', 'main', '--tags');
  let source = process.env.RELEASE_SOURCE_SHA || process.env.GITHUB_SHA || git('rev-parse','HEAD');
  const reserved=JSON.parse(readFileSync('release.json'));
  // A manual retry can start at the bot's version commit rather than its source commit.
  if(reserved.source && git('tag','--points-at',source).split('\n').includes(`release-candidate/${reserved.source}`)) source=reserved.source;
  const candidate = `release-candidate/${source}`;
  const tags = git('tag','--list').split('\n');
  if (tags.includes(candidate)) {
    git('checkout','--detach',candidate);
    const state=JSON.parse(readFileSync('release.json'));
    if(state.source !== source) throw Error('Candidate source mismatch');
    if(previous && compare(state.version.split('.'), previous.slice(1).split('.')) <= 0) { output({ready:false}); process.exit(0); }
    output({ready:true, ...state, sha:git('rev-parse','HEAD')}); process.exit(0);
  }
  if(git('rev-parse','origin/main') !== source) { output({ready:false, reason:'Superseded by a newer main push'}); process.exit(0); }
  // Ignore documentation and tests alone, but include build scripts, assets and pinned payloads.
  const changed=git('diff-tree','--no-commit-id','--name-only','-r',...(previous ? [previous,source] : ['--root',source])).split('\n');
  const significant=changed.some(p => /^(release\.json$|App\/|iOSLocalServer\/|MacApp\/|MacLocalUI\/|ShareExtension\/|Widgets\/|MacShareExtension\/|SafariWebExtension\/|Sources\/|ServerApp\/(Sources\/|Package\.|build\.sh|prepare\.sh|bundle-metadata\.py|core-image\.json)|scripts\/|\.github\/workflows\/(release|build|testflight)\.ya?ml$|ArchiveBox\.xcodeproj\/|project\.yml$|Package\.)/.test(p));
  if(!significant) { output({ready:false,reason:'No app or packaging changes'}); process.exit(0); }
  const state=JSON.parse(readFileSync('release.json'));
  const occupied=tags.filter(t=>versionPattern.test(t)).map(t=>t.slice(1).split('.'));
  let numbers=state.version.split('.');
  for(const v of occupied) if(compare(v,numbers)>0) numbers=v;
  // An explicit, unreserved baseline is used exactly once before patch bumps resume.
  const freshBaseline=!state.source && occupied.every(v=>compare(state.version.split('.'),v)>0);
  const version=freshBaseline ? state.version : `${numbers[0]}.${numbers[1]}.${Number(numbers[2])+1}`;
  const next={version,build:state.build+1,source};
  if(process.argv.includes('--dry-run')) { output({ready:true,...next}); process.exit(0); }
  writeFileSync('release.json',JSON.stringify(next,null,2)+'\n');
  git('config','user.name','ArchiveBox Release Bot');
  git('config','user.email','release-bot@archivebox.io');
  git('add','release.json');git('commit','-m',`Bump release version to ${version}`);
  git('tag',candidate);
  // Atomic push fails safely if main advanced; never force someone else's commits away.
  git('push','--atomic','origin','HEAD:refs/heads/main',`refs/tags/${candidate}`);
  output({ready:true,...next,sha:git('rev-parse','HEAD')});
} else if(process.argv[2] === 'publish') {
  const state=JSON.parse(readFileSync('release.json'));
  const tag=`v${state.version}`, sha=git('rev-parse','HEAD');
  if(git('rev-parse',`release-candidate/${state.source}`)!==sha) throw Error('Not the reserved candidate');
  if(previous) git('merge-base','--is-ancestor',previous,sha);
  // GitHub's workflow token cannot tag an older workflow revision. Leave
  // publication to the queued push, never retarget these binaries to main.
  git('fetch', 'origin', 'main');
  const workflows = git('diff','--name-only',sha,'origin/main','--','.github/workflows',':!.github/workflows/pages.yml');
  if (workflows) {
    output({published:false, reason:'Superseded by newer workflows on main'});
    process.exit(0);
  }
  const body={tag_name:tag,target_commitish:sha,...(previous?{previous_tag_name:previous}:{})};
  const generated=JSON.parse(execFileSync('gh',['api',`repos/${repo}/releases/generate-notes`,'--input','-'],{input:JSON.stringify(body),encoding:'utf8'})).body;
  const contributorBlock=generated.match(/^## (?:New )?Contributors\n[\s\S]*?(?=^## |^\*\*Full Changelog|$(?![\s\S]))/m)?.[0]||'';
  const contributorLines=contributorBlock.split('\n').filter(line=>!/@pirate\b|Nick Sweeting/i.test(line));
  const contributors=contributorLines.slice(1).some(line=>line.trim())?contributorLines.join('\n').trim():'';
  const range=previous?`${previous}..${sha}`:sha;
  const commits=git('log','--reverse','--format=%H%x09%s',range).split('\n').filter(Boolean)
    .map(line=>{const [id,title]=line.split('\t');return `- [${id.slice(0,7)}](https://github.com/${repo}/commit/${id}) ${title}`;}).join('\n');
  const link=process.env.TESTFLIGHT_PUBLIC_URL;
  if(!/^https:\/\/testflight\.apple\.com\/join\/[A-Za-z0-9]+$/.test(link||'')) throw Error('Configure the real public TestFlight invitation URL');
  const changelog=previous?`[\`${previous}...${tag}\`](https://github.com/${repo}/compare/${previous}...${tag})`:`[\`${tag}\`](https://github.com/${repo}/commits/${tag})`;
  const notes=`## Install\n\n- 🍏 **macOS:** Download \`ArchiveBox.app.zip\` from the Assets section below. Unzip and drag it to your \`/Applications\` folder, then open it. You may need to \`Right Click > Open\` to launch it the first time.\n- 🖥️ **Mac server:** Download \`ArchiveBox.Server.app.zip\` to run a local ArchiveBox server.\n- 📱 **iPhone / iPad:** Install ArchiveBox.app through [TestFlight](${link}).\n- **Other platforms:** See [archivebox.io](https://archivebox.io/) for server installation options.\n\n[💻 Screenshots](https://app.archivebox.io/screenshots/) · [📖 Documentation](https://docs.archivebox.io/) · [💬 \`@ArchiveBoxApp\`](https://x.com/ArchiveBoxApp) · [🐞 Report a bug](https://github.com/${repo}/issues?q=sort%3Aupdated-desc+is%3Aissue+state%3Aopen)\n\n**Full Changelog:** ${changelog}\n\n## All changes\n\n${commits}\n\nSource: [\`${sha.slice(0,7)}\`](https://github.com/${repo}/commit/${sha})${contributors?`\n\n${contributors}`:''}\n`;
  writeFileSync('dist/release-notes.md',notes);
  const existing=listReleases().find(r=>r.tag_name===tag);
  if(existing && !existing.draft) throw Error('Public release is immutable');
  // The Releases API creates the tag at the verified candidate SHA. GitHub's
  // workflow token can publish releases, but a git tag push containing a changed
  // workflow file is rejected without a separate workflows permission.
  if(!existing) gh('release','create',tag,'--repo',repo,'--target',sha,'--draft','--title',tag,'--notes-file','dist/release-notes.md');
  const assets=['ArchiveBox.app.zip','ArchiveBox.Server.app.zip'];
  gh('release','upload',tag,'--repo',repo,'--clobber',...assets.map(a=>`dist/${a}#${a.replace('ArchiveBox.Server', 'ArchiveBox Server')}`));
  // Drafts are omitted by GitHub's tag lookup; the authenticated list includes them.
  const candidate=listReleases().find(r=>r.tag_name===tag);
  const release=candidate && JSON.parse(gh('api', `repos/${repo}/releases/${candidate.id}`));
  if(!release?.draft || release.tag_name!==tag || release.target_commitish!==sha) throw Error('Draft release target differs from the tested candidate');
  for(const name of assets) {
    const hash=run('/usr/bin/shasum',['-a','256',`dist/${name}`]).split(' ')[0];
    if(!release.assets.some(a=>a.name===name && a.state==='uploaded' && a.digest===`sha256:${hash}`)) throw Error(`Uploaded asset digest mismatch: ${name}`);
  }
  gh('release','edit',tag,'--repo',repo,'--draft=false','--latest','--title',tag,'--notes-file','dist/release-notes.md');
  const tagSha=git('ls-remote','origin',`refs/tags/${tag}`).split('\t')[0];
  if(tagSha!==sha) throw Error('Published release tag points elsewhere');
  // Keep the existing Sparkle feed URL; never replace the immutable versioned ZIPs.
  const feed=listReleases().find(r=>r.tag_name==='server-updates');
  if(!feed) gh('release','create','server-updates','--repo',repo,'--target',sha,'--prerelease','--latest=false','--title','ArchiveBox Server update feed','--notes','Stable Sparkle feed. Download apps from the versioned releases.');
  gh('release','upload','server-updates','--repo',repo,'--clobber','dist/appcast.xml');
  if(process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY,`Published [${tag}](https://github.com/${repo}/releases/tag/${tag}) with both notarized apps.\n`);
} else throw Error('Use prepare or publish');
