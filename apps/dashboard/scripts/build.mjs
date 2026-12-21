import {readFileSync,writeFileSync,mkdirSync,copyFileSync,rmSync} from 'node:fs';
import {Script} from 'node:vm';
const root=new URL('../',import.meta.url),read=p=>readFileSync(new URL(p,root),'utf8');
const js=read('src/app.js');new Script(js);new Script(read('src/login.js'));
rmSync(new URL('dist/',root),{recursive:true,force:true});mkdirSync(new URL('dist/',root),{recursive:true});
writeFileSync(new URL('dist/index.html',root),read('src/index.html').replace('/*STYLE*/',()=>read('src/style.css')).replace('/*SCRIPT*/',()=>js));
for(const f of ['login.html','login.js','login.css','ibiza.webp','_headers'])copyFileSync(new URL('src/'+f,root),new URL('dist/'+f,root));
console.log('IBIZA-AUTH01 build OK');
