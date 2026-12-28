import { writeFile } from 'node:fs/promises';

const repo = 'veronalabs/rekr';
const headers = { Accept: 'application/vnd.github+json' };
if (process.env.GH_TOKEN) headers.Authorization = 'Bearer ' + process.env.GH_TOKEN;
const res = await fetch('https://api.github.com/repos/' + repo + '/releases?per_page=100', { headers });
if (!res.ok) throw Error('GitHub releases returned ' + res.status);
const releases = await res.json();
const match = releases
  .filter(r => !r.draft && r.published_at)
  .sort((a,b) => Date.parse(b.published_at) - Date.parse(a.published_at))
  .map(r => ({release:r, asset:r.assets.find(a => a.name === 'Rekr.dmg' && a.state === 'uploaded' && a.size > 0)}))
  .find(item => item.asset);
if (!match) throw Error('No published release contains Rekr.dmg');
const {release, asset} = match;
const data = {tag: release.tag_name, url: release.html_url, download: asset.browser_download_url, bytes: asset.size};
console.log(data);
await writeFile(new URL('./release.json', import.meta.url), JSON.stringify(data, null, 2));
