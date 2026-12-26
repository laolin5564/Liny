import fs from 'node:fs';
import {NtExecutable, NtExecutableResource, Data, Resource} from 'resedit';

const [source, target, version] = process.argv.slice(2);
const pe = NtExecutable.from(fs.readFileSync(source), {ignoreCert: true});
const res = NtExecutableResource.from(pe);
const icon = Data.IconFile.from(fs.readFileSync(new URL('./Liny.ico', import.meta.url)));
const groups = Resource.IconGroupEntry.fromEntries(res.entries);
if (!groups.length) throw Error('找不到 Electron 应用图标。');
for (const group of groups) {
  Resource.IconGroupEntry.replaceIconsForResource(res.entries, group.id, group.lang, icon.icons.map(i=>i.data));
}
const [major, minor, patch] = version.split('.').map(Number);
const infos = Resource.VersionInfo.fromEntries(res.entries);
if (!infos.length) throw Error('找不到 Electron 应用版本。');
for (const vi of infos) {
  for (const locale of vi.getAllLanguagesForStringValues()) {
    vi.setFileVersion(major, minor, patch, 0, locale.lang);
    vi.setProductVersion(major, minor, patch, 0, locale.lang);
    vi.setStringValues(locale, {
      ProductName: 'Liny', FileDescription: 'Liny', CompanyName: 'Liny contributors',
      OriginalFilename: 'Liny.exe', InternalName: 'Liny', LegalCopyright: 'Copyright (c) 2026 Liny contributors'
    });
  }
  vi.outputToResourceEntries(res.entries);
}
res.outputResource(pe);
fs.writeFileSync(target, Buffer.from(pe.generate()));
