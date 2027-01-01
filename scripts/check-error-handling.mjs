import { readdirSync,readFileSync } from 'node:fs';
import { join } from 'node:path';

const roots=['apps/client/lib','apps/server/src','apps/client/windows/runner',
  'apps/client/android/app/src/main','packaging/voice'];
const emptyCatch=/(?:\bcatch\s*(?:\([^)]*\))?|\.catch\(\([^)]*\)\s*=>)\s*\{\s*\}/g;
let scanned=0;
function inspect(root) {
  for(const file of readdirSync(root,{withFileTypes:true})){
    const path=join(root,file.name);
    if(file.isDirectory() && !['test','node_modules'].includes(file.name)) inspect(path);
    if(!file.isFile() || !/\.(dart|ts|kt|cpp|h|mjs)$/.test(file.name) || file.name.includes('.test.'))continue;
    scanned++;
    const code=readFileSync(path,'utf8');
    for(const hit of code.matchAll(emptyCatch)){
      console.error(path+':'+code.slice(0,hit.index).split('\n').length+' missing error handling');
      process.exitCode=1;
    }
  }
}
roots.forEach(inspect);
if(!process.exitCode) console.log('No empty exception handlers in '+scanned+' application files');
