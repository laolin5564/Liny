'use strict';
const fs = require('node:fs');
const path = require('node:path');
const esbuild = require('esbuild');
process.chdir(path.resolve(__dirname, '..'));

const ui = esbuild.buildSync({
  entryPoints: ['renderer/ui.mjs'], outfile: 'renderer/ui.js', platform: 'browser',
  bundle: true, loader:{'.css':'text'}, minify: true, target: 'chrome130', format: 'iife', legalComments: 'inline', metafile: true
});
if (process.argv.includes('--ui')) process.exit(0);

const dest = path.resolve('../.build/desktop/app');
fs.rmSync(dest, {recursive: true, force: true});
fs.mkdirSync(path.join(dest, 'renderer'), {recursive: true});
const main = esbuild.buildSync({
  entryPoints: {main:'main.cjs','line-diff':'lib/line-diff.cjs'}, outdir:dest,
  outExtension:{'.js':'.cjs'}, platform:'node',
  bundle: true, target: 'node22', format: 'cjs', external: ['electron','@lydell/node-pty'], legalComments: 'inline', metafile: true
});
const {name, productName, version, description, author, license} = require('../package.json');
fs.writeFileSync(path.join(dest,'package.json'), JSON.stringify({
  name, productName, version, description, author, license, main: 'main.cjs'
}, null, 2));
for (const file of ['preload.cjs', 'renderer/index.html', 'renderer/ui.js', 'renderer/style.css', 'renderer/liny.png']) {
  fs.copyFileSync(file, path.join(dest, file));
}
fs.copyFileSync('../LICENSE', path.join(dest, 'LICENSE'));
fs.cpSync('../Resources/PromptDefaults',path.join(dest,'PromptDefaults'),{recursive:true});
const deps = new Set(['node_modules/@lydell/node-pty']);
// Keep the native entry point external. package.py selects the binary for each target.
fs.cpSync('node_modules/@lydell/node-pty', path.join(dest,'node_modules/@lydell/node-pty'),{recursive:true});
for (const build of [ui, main]) {
  for (const {inputs} of Object.values(build.metafile.outputs)) {
    for (const [file, usage] of Object.entries(inputs)) {
      const root = /^(.*\bnode_modules\/(?:@[^/]+\/)?[^/]+)\//.exec(file)?.[1];
      if (root && usage.bytesInOutput) deps.add(root);
    }
  }
}
const notices = [];
for (const dir of [...deps].sort()) {
  const pkg = JSON.parse(fs.readFileSync(path.join(dir,'package.json')));
  const files = fs.readdirSync(dir).filter(n=>/^(?:licen[cs]e|copying|notice)(?:[.-].+)?$/i.test(n));
  if (!files.length) throw new Error('请补充许可原文 ' + pkg.name);
  notices.push([pkg.name + ' ' + pkg.version, ...files.map(n=>fs.readFileSync(path.join(dir,n), 'utf8'))].join('\n\n'));
}
fs.writeFileSync(path.join(dest, 'THIRD-PARTY-NOTICES.txt'), notices.join('\n\n----------------------------------------\n\n'));
console.log('已构建 Liny ' + version + '，已附 ' + notices.length + ' 个依赖的许可声明。');
